//
//  RatingBesideWorkTests.swift
//  ShrikeCoreTests
//
//  The stars are also written into the files. On a network disk that takes a while for many photos, and the rating
//  store answers meanwhile. Whatever happens to a photo at that time, in the end its file says what the store says.
//

import XCTest
import os
import GRDB
import ImageIO
import UniformTypeIdentifiers
@testable import ShrikeCore

final class RatingBesideWorkTests: XCTestCase {

    private var dir: URL!
    private var store: MetadataStore!

    override func setUpWithError() throws {
        dir = TestScratch.directory.appendingPathComponent("RatingBeside-\(UUID().uuidString)", isDirectory: true).resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        store = try MetadataStore(databaseURL: dir.appendingPathComponent("db/m.sqlite"), writeFileAttributes: { true })
    }
    override func tearDown() {
        FileAttributes.beforeWriteForTesting.withLock { $0 = nil }
        try? FileManager.default.removeItem(at: dir)
        super.tearDown()
    }

    private func file(_ name: String, _ text: String = "photo") throws -> URL {
        let url = dir.appendingPathComponent(name)
        try Data(text.utf8).write(to: url)
        return url
    }

    /// The first write into `url` starts `body` and goes on when it is done, or after the limit (a store that
    /// is blocked by the write never lets it finish). True: it was done in time.
    private func during(_ url: URL, _ body: @escaping @Sendable () async throws -> Void, while work: () async throws -> Void) async throws -> Bool {
        let first = OSAllocatedUnfairLock(initialState: true), inTime = OSAllocatedUnfairLock(initialState: false)
        FileAttributes.beforeWriteForTesting.withLock { $0 = { at in
            guard at == url, first.withLock({ let was = $0; $0 = false; return was }) else { return }
            let done = DispatchSemaphore(value: 0)
            Task.detached { do { try await body() } catch { XCTFail("\(error)") }; done.signal() }
            let isDone = done.wait(timeout: .now() + TestWait.limit) == .success
            inTime.withLock { $0 = isDone }
        } }
        try await work()
        return inTime.withLock { $0 }
    }

    func testTheStoreAnswersWhileStarsAreWrittenIntoTheFiles() async throws {
        let urls = try (0..<70).map { try file("\($0).jpg") }, other = try file("other.jpg"), store = self.store!
        try await store.setRating(3, for: other)
        let answered = try await during(urls[1], { let stars = try await store.rating(for: other); XCTAssertEqual(stars, 3) }) {
            try await store.setRatings(Dictionary(uniqueKeysWithValues: urls.map { ($0, 4) }))
        }
        XCTAssertTrue(answered)
        XCTAssertEqual(Set(urls.map { FileAttributes.rating(at: $0) }), [4], "all are written when the call is over")
        XCTAssertNil(FileAttributes.flag(at: urls[0]), "only what was set")
    }

    func testTheLastOfTwoQuickRatingsIsInTheFile() async throws {
        let url = try file("a.jpg"), store = self.store!
        for (first, second) in [(5, 2), (2, 0)] {
            let inTime = try await during(url, { try await store.setRating(second, for: url) }) { try await store.setRating(first, for: url) }
            XCTAssertTrue(inTime)
            let stars = try await store.rating(for: url)
            XCTAssertEqual(stars, second)
            XCTAssertEqual(FileAttributes.rating(at: url), second)
        }
        let inTime = try await during(url, { try await store.setFlag(true, for: url) }) { try await store.setRating(3, for: url) }
        XCTAssertTrue(inTime)
        XCTAssertEqual(FileAttributes.rating(at: url), 3)
        XCTAssertEqual(FileAttributes.flag(at: url), true)
    }

    /// Renamed or moved meanwhile, and another photo has the name: the stars are on the one that was rated.
    func testAPhotoThatIsMovedMeanwhileTakesItsStarsAlong() async throws {
        let url = try file("a.jpg"), moved = dir.appendingPathComponent("b.jpg"), store = self.store!
        let inTime = try await during(url, {
            try FileManager.default.moveItem(at: url, to: moved)
            try Data("another photo".utf8).write(to: url)
            try await store.rekey(from: url, to: moved)
        }) { try await store.setRating(5, for: url) }
        XCTAssertTrue(inTime)
        XCTAssertEqual(FileAttributes.rating(at: moved), 5)
        XCTAssertNil(FileAttributes.rating(at: url), "the photo that has the name now")
        let stars = try await store.rating(for: moved), other = try await store.rating(for: url)
        XCTAssertEqual([stars, other], [5, 0])
    }

    /// A photo that is looked at before it is rated, because its camera data are known.
    private func picture(_ name: String) throws -> URL {
        let url = dir.appendingPathComponent(name), data = NSMutableData()
        let context = try XCTUnwrap(CGContext(data: nil, width: 8, height: 8, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        let dest = try XCTUnwrap(CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(dest, try XCTUnwrap(context.makeImage()), nil)
        XCTAssertTrue(CGImageDestinationFinalize(dest))
        try (data as Data).write(to: url)
        return url
    }

    /// While Shrike looks at many photos on a slow disk, a rating somewhere else does not stand in line behind them.
    /// Nor does one of a photo that is among them, and it is the last word.
    func testARatingDoesNotWaitForTheLooksAtManyPhotos() async throws {
        let urls = try (0..<70).map { try picture("\($0).jpg") }, other = try picture("other.jpg"), store = self.store!
        try await store.setRating(1, for: urls + [other])
        await store.waitForProof()
        // The first four looks do not come back until `slowDisk` lets them.
        let looks = OSAllocatedUnfairLock(initialState: 0), began = expectation(description: "all lanes are taken"), slowDisk = DispatchSemaphore(value: 0)
        FileNow.onStat = {
            let turn = looks.withLock { $0 += 1; return $0 }
            if turn == 4 { began.fulfill() }
            if turn <= 4 { slowDisk.wait() }
        }
        defer { FileNow.onStat = nil }
        let many = Task.detached { _ = await store.records(for: urls) }
        await fulfillment(of: [began], timeout: TestWait.limit)
        let rated = expectation(description: "rated")
        let rating = Task.detached {
            try await store.setRating(5, for: other)
            try await store.setRating(4, for: urls[0])
            rated.fulfill()
        }
        await fulfillment(of: [rated], timeout: TestWait.limit)
        for _ in 0..<4 { slowDisk.signal() }
        await many.value
        try await rating.value
        let records = await store.records(for: [other, urls[0], urls[1]])
        XCTAssertEqual([other, urls[0], urls[1]].map { records[$0]?.rating }, [5, 4, 1])
        XCTAssertEqual([other, urls[0], urls[1]].map { FileAttributes.rating(at: $0) }, [5, 4, 1])
    }

    /// The same, seen before Shrike has reported the move.
    func testAnotherPhotoAtTheNameNeverGetsTheStars() async throws {
        let url = try file("a.jpg"), moved = dir.appendingPathComponent("b.jpg"), store = self.store!
        _ = try await during(url, {
            try FileManager.default.moveItem(at: url, to: moved)
            try Data("another photo".utf8).write(to: url)
        }) { try await store.setRating(5, for: url) }
        XCTAssertNil(FileAttributes.rating(at: url))
        try await store.rekey(from: url, to: moved)
        XCTAssertEqual(FileAttributes.rating(at: moved), 5)
    }

    /// Turned or saved meanwhile: another file with other bytes, the same photo.
    func testAPhotoThatIsSavedMeanwhileHasItsStars() async throws {
        let url = try file("a.jpg"), new = try file(".new", "photo, turned"), store = self.store!
        _ = try await during(url, { _ = try FileManager.default.replaceItemAt(url, withItemAt: new) }) { try await store.setRating(5, for: url) }
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), "photo, turned")
        XCTAssertEqual(FileAttributes.rating(at: url), 5)
    }

    /// As before: a caller that is cancelled after the database has the stars still leaves them in the file.
    func testACancelDoesNotStopIt() async throws {
        let url = try file("a.jpg"), store = self.store!, box = OSAllocatedUnfairLock<Task<Void, any Error>?>(initialState: nil)
        _ = try await during(url, {
            while box.withLock({ $0 }) == nil { await Task.yield() }
            box.withLock { $0 }?.cancel()
        }) {
            let task = Task { try await store.setRating(5, for: url) }
            box.withLock { $0 = task }
            _ = try? await task.value
        }
        XCTAssertEqual(FileAttributes.rating(at: url), 5)
    }

    /// Two files made within a moment, and one takes the name of the other between the store and the file.
    func testAPhotoMadeInTheSameMomentNeverGetsTheStars() async throws {
        for round in 0..<20 {
            let url = try file("m\(round).jpg"), other = try file("n\(round)", "another photo"), store = self.store!
            _ = try await during(url, { _ = rename(other.path, url.path) }) { try await store.setRating(5, for: url) }
            XCTAssertNil(FileAttributes.rating(at: url), "round \(round)")
        }
    }
}

/// What a read of a folder costs: one look for each rated photo whose camera data are known, none for the others.
final class RatingReadCostTests: XCTestCase {

    private var dir: URL!
    override func setUpWithError() throws {
        dir = TestScratch.directory.appendingPathComponent("ReadCost-\(UUID().uuidString)", isDirectory: true).resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }
    override func tearDown() {
        FileNow.onStat = nil
        FileNow.onHeaderRead = nil
        try? FileManager.default.removeItem(at: dir)
        super.tearDown()
    }

    func testAReadLooksAndOpensNoMoreThanItMust() async throws {
        for rowsHaveProof in [true, false] {
            let database = dir.appendingPathComponent("db/\(rowsHaveProof).sqlite")
            let store = try MetadataStore(databaseURL: database, writeFileAttributes: { false })
            let context = try XCTUnwrap(CGContext(data: nil, width: 8, height: 8, bitsPerComponent: 8, bytesPerRow: 0,
                space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
            let data = NSMutableData(), dest = try XCTUnwrap(CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil))
            CGImageDestinationAddImage(dest, try XCTUnwrap(context.makeImage()), [kCGImagePropertyExifDictionary: [
                kCGImagePropertyExifDateTimeOriginal: "2023:11:14 22:13:20", kCGImagePropertyExifExposureTime: 0.01]] as CFDictionary)
            XCTAssertTrue(CGImageDestinationFinalize(dest))
            let urls = (0..<40).map { dir.appendingPathComponent("\(rowsHaveProof)-\($0).jpg") }
            func setDates(_ urls: [URL], _ start: Double) throws {
                for (i, url) in urls.enumerated() {
                    let date = Date(timeIntervalSince1970: start + Double(i) * 7)
                    try FileManager.default.setAttributes([.creationDate: date, .modificationDate: date], ofItemAtPath: url.path)
                }
            }
            for url in urls { try (data as Data).write(to: url) }
            try setDates(urls, 1_700_000_000)
            try await store.setRating(3, for: urls)
            await store.waitForProof()
            if !rowsHaveProof {
                try await DatabaseQueue(path: database.path).write { try $0.execute(sql: "UPDATE file_metadata SET proof_mtime = NULL, captured = NULL, exposure = NULL") }
            }
            let looks = OSAllocatedUnfairLock(initialState: 0), opens = OSAllocatedUnfairLock(initialState: 0)
            FileNow.onStat = { looks.withLock { $0 += 1 } }
            FileNow.onHeaderRead = { _ in opens.withLock { $0 += 1 } }
            func read(_ step: String, looks wantLooks: Int, opens wantOpens: Int, line: UInt = #line) async {
                looks.withLock { $0 = 0 }
                opens.withLock { $0 = 0 }
                let records = await store.records(for: urls)
                XCTAssertEqual(looks.withLock { $0 }, rowsHaveProof ? wantLooks : 0, "\(step), proof \(rowsHaveProof): looks", line: line)
                XCTAssertEqual(opens.withLock { $0 }, rowsHaveProof ? wantOpens : 0, "\(step), proof \(rowsHaveProof): opens", line: line)
                XCTAssertTrue(records.values.allSatisfy { $0.rating == 3 }, step, line: line)
            }
            await read("nothing changed", looks: 40, opens: 0)
            try setDates(Array(urls[7...7]), 1_690_000_000)
            await read("one photo with older dates", looks: 40, opens: 1)
            await read("the same again", looks: 40, opens: 0)
            try setDates(urls, 1_680_000_000)
            await read("all with older dates", looks: 40, opens: 40)
            await read("the same again", looks: 40, opens: 0)
            FileNow.onStat = nil
            FileNow.onHeaderRead = nil
        }
    }
}

/// Two photos swap their names in the Finder. Nothing in the files proves it: the stars stay with the name.
final class SwappedStarsStoreTests: XCTestCase {

    func testTheStarsStayWithTheName() async throws {
        let dir = TestScratch.directory.appendingPathComponent("SwappedStore-\(UUID().uuidString)", isDirectory: true).resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try MetadataStore(databaseURL: dir.appendingPathComponent("db/m.sqlite"), writeFileAttributes: { false })
        let a = dir.appendingPathComponent("a.jpg"), b = dir.appendingPathComponent("b.jpg"), t = dir.appendingPathComponent("t")
        try Data("photo a".utf8).write(to: a)
        try Data("another photo".utf8).write(to: b)
        try await store.setRating(5, for: a)
        await store.waitForProof()
        for (from, to) in [(a, t), (b, a), (t, b)] { try FileManager.default.moveItem(at: from, to: to) }
        let records = await store.records(for: [a, b])
        XCTAssertEqual([a, b].map { records[$0]?.rating }, [5, 0])
    }
}

//
//  StarsAfterASecondSwapTests.swift
//  ShrikeCoreTests
//
//  Two photos swap their names in the Finder, get new stars, and swap back. The store still has the older stars of
//  each photo under the name it has again; the newer ones win, in the store and in the files.
//

import XCTest
import ImageIO
import UniformTypeIdentifiers
import os
@testable import ShrikeCore

final class StarsAfterASecondSwapTests: XCTestCase {

    private var dir: URL!
    private let start = 1_700_000_000.0
    private var a: URL { dir.appendingPathComponent("a.jpg") }
    private var b: URL { dir.appendingPathComponent("b.jpg") }

    override func setUpWithError() throws {
        dir = TestScratch.directory.appendingPathComponent("SecondSwap-\(UUID().uuidString)", isDirectory: true).resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }
    override func tearDown() {
        FileNow.onStat = nil
        try? FileManager.default.removeItem(at: dir)
        super.tearDown()
    }

    private func store(attributes: Bool = true) throws -> MetadataStore {
        try MetadataStore(databaseURL: dir.appendingPathComponent("db-\(UUID().uuidString)/m.sqlite"), writeFileAttributes: { attributes })
    }

    /// A photo as it is on a card: its date is the camera's. `number` makes the date, the exposure and the size its own.
    private func shoot(_ url: URL, _ number: Int) throws {
        let date = Date(timeIntervalSince1970: start + Double(number) * 3600), format = DateFormatter()
        format.locale = Locale(identifier: "en_US_POSIX")
        format.dateFormat = "yyyy:MM:dd HH:mm:ss"
        let context = try XCTUnwrap(CGContext(data: nil, width: 8, height: 8, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        let data = NSMutableData(), dest = try XCTUnwrap(CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(dest, try XCTUnwrap(context.makeImage()), [kCGImagePropertyExifDictionary: [
            kCGImagePropertyExifDateTimeOriginal: format.string(from: date), kCGImagePropertyExifExposureTime: 0.01 * Double(number)]] as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(dest))
        try? FileManager.default.removeItem(at: url)
        try (data as Data + Data(count: number)).write(to: url)
        try FileManager.default.setAttributes([.creationDate: date, .modificationDate: date], ofItemAtPath: url.path)
    }
    private func swap(_ x: URL, _ y: URL) throws {
        let t = dir.appendingPathComponent("t")
        for (from, to) in [(x, t), (y, x), (t, y)] { try FileManager.default.moveItem(at: from, to: to) }
    }
    private func rate(_ store: MetadataStore, _ stars: [(URL, Int)]) async throws {
        for (url, stars) in stars { try await store.setRating(stars, for: url) }
        await store.waitForProof()
    }
    private func read(_ store: MetadataStore, _ urls: [URL], oneByOne: Bool = false) async -> [Int?] {
        if oneByOne { for url in urls { _ = await store.records(for: [url]) } }
        let records = await store.records(for: urls)
        return urls.map { records[$0]?.rating }
    }
    private func inFiles(_ urls: [URL]) -> [Int?] { urls.map { FileAttributes.rating(at: $0) } }

    func testTheNewerStarsWin() async throws {
        for oneByOne in [false, true] {
            for order in [[a, b], [b, a]] {
                let store = try store(), step = "one by one \(oneByOne), \(order[0].lastPathComponent) first"
                try shoot(a, 1)
                try shoot(b, 2)
                try await rate(store, [(a, 5), (b, 1)])
                try swap(a, b)
                _ = await read(store, order, oneByOne: oneByOne)
                // `a` is the second photo now.
                try await rate(store, [(a, 2), (b, 4)])
                try swap(a, b)
                _ = await read(store, order, oneByOne: oneByOne)
                let back = await read(store, [a, b])
                XCTAssertEqual(back, [4, 2], step)
                XCTAssertEqual(inFiles([a, b]), [4, 2], step)
                // And again, with only one of them rated: also to no stars.
                try swap(a, b)
                _ = await read(store, order, oneByOne: oneByOne)
                try await rate(store, [(b, 0)])
                try swap(a, b)
                _ = await read(store, order, oneByOne: oneByOne)
                let third = await read(store, [a, b])
                XCTAssertEqual(third, [0, 2], step)
                XCTAssertEqual(inFiles([a, b]), [0, 2], step)
            }
        }
    }

    /// A read of many photos on a slow disk has asked the store already, and the photo is rated before it goes on.
    /// Its rows are older than the rating: it must not put them back.
    func testARatingDuringASlowReadIsTheLastWord() async throws {
        let store = try store(), rest = (3..<71).map { dir.appendingPathComponent("\($0).jpg") }
        try shoot(a, 1)
        try shoot(b, 2)
        for (i, url) in rest.enumerated() { try shoot(url, i + 3) }
        try await rate(store, [(a, 5), (b, 1)])
        try await store.setRating(3, for: rest)
        await store.waitForProof()
        try swap(a, b)
        _ = await read(store, [a, b])
        try await rate(store, [(a, 2), (b, 4)])
        try swap(a, b)
        let looks = OSAllocatedUnfairLock(initialState: 0), began = expectation(description: "the read is looking"), slowDisk = DispatchSemaphore(value: 0)
        FileNow.onStat = {
            let turn = looks.withLock { $0 += 1; return $0 }
            if turn == 4 { began.fulfill() }
            if turn <= 4 { slowDisk.wait() }
        }
        let all = [a, b] + rest, a = self.a
        let slow = Task.detached { _ = await store.records(for: all) }
        await fulfillment(of: [began], timeout: TestWait.limit)
        let rated = expectation(description: "rated")
        let rating = Task.detached { try await store.setRating(3, for: a); rated.fulfill() }
        await fulfillment(of: [rated], timeout: TestWait.limit)
        for _ in 0..<4 { slowDisk.signal() }
        await slow.value
        try await rating.value
        let now = await read(store, [self.a, b])
        XCTAssertEqual(now, [3, 2])
        XCTAssertEqual(inFiles([self.a, b]), [3, 2])
    }

    /// Stars that are only in the store: they are switched off for files, or the photo can't be written. Nothing in the
    /// file says whose the younger row is, so the photo gets its own stars back and not those of its deleted copy.
    func testTheStarsOfADeletedCopyAreNotTaken() async throws {
        let copy = dir.appendingPathComponent("a copy.jpg"), away = dir.appendingPathComponent("away.jpg"), other = dir.appendingPathComponent("c.jpg")
        for isReadOnly in [false, true] {
            let store = try store(attributes: isReadOnly)
            try shoot(a, 1)
            try shoot(other, 3)
            if isReadOnly { try FileManager.default.setAttributes([.posixPermissions: 0o444], ofItemAtPath: a.path) }
            try FileManager.default.copyItem(at: a, to: copy)
            try await rate(store, [(a, 5)])
            // Another photo is at `a` for a while.
            try FileManager.default.moveItem(at: a, to: away)
            try FileManager.default.moveItem(at: other, to: a)
            _ = await read(store, [a, copy])
            try await rate(store, [(copy, 2)])
            XCTAssertEqual(inFiles([away, copy]), [nil, nil])
            try FileManager.default.removeItem(at: copy)
            try FileManager.default.removeItem(at: a)
            try FileManager.default.moveItem(at: away, to: a)
            let back = await read(store, [a])
            XCTAssertEqual(back, [5], "read-only \(isReadOnly)")
        }
    }

    /// Right before, too.
    func testNotRatedAgainOrNotLookedAt() async throws {
        for isRated in [false, true] {
            let store = try store()
            try shoot(a, 1)
            try shoot(b, 2)
            try await rate(store, [(a, 5), (b, 1)])
            try swap(a, b)
            if !isRated { _ = await read(store, [a, b]) }
            try swap(a, b)
            if isRated { try await rate(store, [(a, 3)]) }
            let back = await read(store, [a, b])
            XCTAssertEqual(back, [isRated ? 3 : 5, 1])
            XCTAssertEqual(inFiles([a, b]), [isRated ? 3 : 5, 1])
        }
    }

    /// A copy made in the Finder has the size, the dates and the camera data of the photo, and stars of its own.
    func testTheStarsOfACopyAreNotTaken() async throws {
        let copy = dir.appendingPathComponent("a copy.jpg"), away = dir.appendingPathComponent("away.jpg"), other = dir.appendingPathComponent("c.jpg")
        for attributes in [true, false] {
            for copyIsMoved in [false, true] {
                let store = try store(attributes: attributes)
                try shoot(a, 1)
                try shoot(other, 3)
                try await rate(store, [(a, 5)])
                try? FileManager.default.removeItem(at: copy)
                try FileManager.default.copyItem(at: a, to: copy)
                // Another photo is at `a` for a while.
                try FileManager.default.moveItem(at: a, to: away)
                try FileManager.default.moveItem(at: other, to: a)
                _ = await read(store, [a, copy])
                try await rate(store, [(copy, 2)])
                if copyIsMoved {
                    try FileManager.default.removeItem(at: copy)
                    try FileManager.default.moveItem(at: a, to: copy)
                } else { try FileManager.default.removeItem(at: a) }
                try FileManager.default.moveItem(at: away, to: a)
                let back = await read(store, [a, copy])
                XCTAssertEqual(back[0], 5, "attributes \(attributes), copy moved \(copyIsMoved)")
                if !copyIsMoved { XCTAssertEqual(back[1], 2) }
                if attributes { XCTAssertEqual(inFiles([a]), [5]) }
            }
        }
    }
}

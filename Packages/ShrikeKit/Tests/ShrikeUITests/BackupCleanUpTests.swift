//
//  BackupCleanUpTests.swift
//  ShrikeUITests
//
//  The daily look after the safety copies of moved photos: what it deletes and
//  what not, that it comes again, and that it never stands in the way.
//

import XCTest
import os
@testable import ShrikeUI
@testable import ShrikeCore
@testable import ShrikeIO

final class BackupCleanUpTests: XCTestCase {

    private var dir: URL!
    private let clock = OSAllocatedUnfairLock(initialState: Date(timeIntervalSince1970: 1_800_000_000))

    override func setUpWithError() throws {
        dir = TestScratch.directory.appendingPathComponent("clean-up-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: dir) }

    private func waitUntil(_ condition: () async -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(6)
        while Date() < deadline {
            if await condition() { return true }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return await condition()
    }

    /// Only the safety copies of moved photos are looked after here. An older
    /// backup stays, however old: that is for the store itself to decide.
    func testAnOldBackupIsNotDeletedByTheDailyRound() async throws {
        let clock = clock, photo = dir.appendingPathComponent("a.jpg")
        let store = BackupStore(root: dir.appendingPathComponent("Backups"), retentionDays: { 30 }, maxBytes: { 0 }, now: { clock.withLock { $0 } })
        try Data("the original".utf8).write(to: photo)
        for version in 1...3 {
            try await store.backup(photo, reason: .save)
            try Data("version \(version)".utf8).write(to: photo)
            await store.noteWritten(photo)
        }
        clock.withLock { $0 += 400 * 86_400 }
        try FileManager.default.removeItem(at: photo)
        await BackupCleanUp.round(FileOps(metadata: nil, backups: store, watchers: nil), pause: .milliseconds(5))
        let left = await store.records(for: photo).count
        XCTAssertEqual(left, 3)
    }

    /// A photo that arrived after a move needs its safety copy no longer. Not
    /// while files are worked on.
    func testItSettlesTheSafetyCopiesOnceNothingRuns() async throws {
        let clock = clock, from = dir.appendingPathComponent("A"), to = dir.appendingPathComponent("B")
        for folder in [from, to] { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
        let photo = from.appendingPathComponent("a.jpg"), arrived = to.appendingPathComponent("a.jpg")
        for url in [photo, arrived] { try Data("a photo".utf8).write(to: url) }
        let store = BackupStore(root: dir.appendingPathComponent("Backups"), retentionDays: { 30 }, maxBytes: { 0 }, now: { clock.withLock { $0 } })
        let ready = try await store.prepareBackup(photo, isSafetyCopy: true)
        let record = try await store.keepAside(ready, photo: UUID(), stays: arrived, guarding: arrived)
        await store.landed([try XCTUnwrap(record)])
        try FileManager.default.removeItem(at: photo)
        clock.withLock { $0 += 2 * 86_400 }
        let ops = FileOps(metadata: nil, backups: store, watchers: nil)
        await FileWorkGate.shared.enter(.copy)
        let round = Task { await BackupCleanUp.round(ops, pause: .milliseconds(5)) }
        try? await Task.sleep(for: .milliseconds(80))   // on purpose: something that must not happen
        var left = await store.allRecords().count
        XCTAssertEqual(left, 1)
        FileWorkGate.shared.leave()
        await round.value
        left = await store.allRecords().count
        XCTAssertEqual(left, 0)
    }

    func testItComesAgainAndEnds() async {
        let count = OSAllocatedUnfairLock(initialState: 0)
        let days = Task { await BackupCleanUp.every(.milliseconds(20)) { count.withLock { $0 += 1 } } }
        let again = await waitUntil { count.withLock { $0 } >= 3 }
        XCTAssertTrue(again)
        days.cancel()
        await days.value
    }

    /// The tests' own services must never clean a real folder by the clock.
    func testNotUnderTests() async throws {
        let store = BackupStore(root: dir.appendingPathComponent("Backups"))
        await BackupCleanUp.everyDay(FileOps(metadata: nil, backups: store, watchers: nil))   // comes back at once
    }
}

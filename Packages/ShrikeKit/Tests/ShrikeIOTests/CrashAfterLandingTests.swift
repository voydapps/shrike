//
//  CrashAfterLandingTests.swift
//  ShrikeIOTests
//
//  Shrike ends right after a photo arrived and before the rating store heard of it. Ratings are not stored
//  with the file here. The photo must have its stars at the next launch.
//

import XCTest
import GRDB
import os
@testable import ShrikeCore
@testable import ShrikeIO

final class CrashAfterLandingTests: XCTestCase {

    private var tmp: IOTempDir!
    private var dest: URL!
    override func setUpWithError() throws { tmp = IOTempDir("CrashAfterLanding"); dest = try tmp.dir("dest") }
    override func tearDown() { tmp.cleanup(); super.tearDown() }

    private var db: URL { tmp.url.appendingPathComponent("db/m.sqlite") }
    private func metadata(_ url: URL? = nil) throws -> MetadataStore { try MetadataStore(databaseURL: url ?? db, writeFileAttributes: { false }) }
    /// Through the store's own connection: it can still be writing in the background.
    private func aside(_ store: MetadataStore) async throws -> Int {
        try await store.readOnlyAccess { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM set_aside") ?? -1 }
    }

    private enum Way: CaseIterable { case copy, moveAcross, moveOnOneDisk }

    /// The database as it was at the moment `step` came for the last file is what the next launch finds.
    private func run(_ way: Way, replace: Bool, metadata: MetadataStore, crashAt step: FileOps.TransferStep?, fail: Bool = false,
                     samePhoto: Bool = false) async throws -> (last: FileOpProgress, crashed: URL, ops: FileOps) {
        for name in ["src", "dest", "db/crash.sqlite", "Backups"] { try? FileManager.default.removeItem(at: tmp.url.appendingPathComponent(name)) }
        dest = try tmp.dir("dest")
        let stars = ["x.jpg": 4, "x.ORF": 2]
        for (name, rating) in stars {
            let source = try tmp.file(name, "new \(name)", in: "src")
            try await metadata.setRating(rating, for: source)
            if replace {
                let old = dest.appendingPathComponent(name)
                if samePhoto { try FileManager.default.copyItem(at: source, to: old) } else { try tmp.file(name, "old \(name), longer", in: "dest") }
                try await metadata.setRating(5, for: old)
            }
        }
        await metadata.waitForProof()
        let db = self.db, crashed = tmp.url.appendingPathComponent("db/crash.sqlite"), count = OSAllocatedUnfairLock(initialState: 0)
        let ops = FileOps(metadata: metadata, backups: BackupStore(root: tmp.url.appendingPathComponent("Backups"), retentionDays: { 30 }, maxBytes: { 0 }),
                          watchers: nil, trashItem: { _ in throw NSError(domain: NSCocoaErrorDomain, code: NSFeatureUnsupportedError) },
                          copyFile: { try FileManager.default.copyItem(at: $0, to: $1) }, sameVolume: { _, _ in way == .moveOnOneDisk },
                          removeFile: { try FileManager.default.removeItem(at: $0) }, checkpoint: { at, _ in
            guard at == step, count.withLock({ $0 += 1; return $0 }) == 2 else { return }
            try? FileManager.default.copyItem(at: db, to: crashed)
            if fail { throw POSIXError(.EIO) }
        })
        let group = try XCTUnwrap(ImageGrouping.group(stars.keys.map { tmp.url.appendingPathComponent("src/\($0)") }, options: .default).first)
        var last: FileOpProgress?
        for try await p in way == .copy ? ops.copy([group], to: dest, conflicts: .always(.replace)) : ops.move([group], to: dest, conflicts: .always(.replace)) { last = p }
        return (try XCTUnwrap(last), crashed, ops)
    }

    func testAPhotoThatJustArrivedHasItsStarsAfterACrash() async throws {
        for way in Way.allCases {
            for (replace, samePhoto) in [(false, false), (true, false), (true, true)] {
                let label = "\(way), replace \(replace), same photo \(samePhoto)"
                try? FileManager.default.removeItem(at: db)
                let store = try metadata()
                let (last, crashed, _) = try await run(way, replace: replace, metadata: store, crashAt: .place, samePhoto: samePhoto)
                XCTAssertTrue(last.failures.isEmpty, label)
                let relaunched = try metadata(crashed)
                for (name, want) in [("x.jpg", 4), ("x.ORF", 2)] {
                    let url = dest.appendingPathComponent(name)
                    let now = await relaunched.records(for: [url])[url]?.rating
                    XCTAssertEqual(now, want, "\(label): \(name)")
                }
                // The next round puts new files in the place of both.
                await store.waitForProof(); await relaunched.waitForProof()
            }
        }
    }

    /// Without a crash nothing of it stays, whether the photo arrived or not, and the stars are right.
    func testNothingIsLeftOfTheAnnouncement() async throws {
        for way in Way.allCases {
            for fail in [false, true] {
                try? FileManager.default.removeItem(at: db)
                let store = try metadata()
                let (last, _, ops) = try await run(way, replace: false, metadata: store, crashAt: .place, fail: fail)
                XCTAssertEqual(last.failures.count, fail ? 1 : 0)
                let left = try await aside(store)
                XCTAssertEqual(left, 0, "\(way), failed \(fail)")
                let there = (fail ? tmp.url.appendingPathComponent("src") : dest!).appendingPathComponent("x.jpg")
                var now = await store.records(for: [there])[there]?.rating
                XCTAssertEqual(now, 4, "\(way), failed \(fail)")
                guard !fail else { await store.waitForProof(); continue }      // the next round has a new file there
                _ = try await ops.undo(last.receipt)
                let leftOfUndo = try await aside(store)
                XCTAssertEqual(leftOfUndo, 0, "\(way), undone")
                let back = tmp.url.appendingPathComponent("src/x.jpg")
                now = await store.records(for: [back])[back]?.rating
                XCTAssertEqual(now, 4, "\(way), undone")
                await store.waitForProof()
            }
        }
    }

    /// The old photo is the same one as the new, with other stars, and the move fails: the old one keeps its own.
    func testTheOldPhotoNeverTakesTheStarsOfTheOneThatDidNotArrive() async throws {
        for way in Way.allCases {
            try? FileManager.default.removeItem(at: db)
            let store = try metadata()
            let (last, _, _) = try await run(way, replace: true, metadata: store, crashAt: .place, fail: true, samePhoto: true)
            XCTAssertEqual(last.failures.count, 1)
            for name in ["x.jpg", "x.ORF"] {
                let url = dest.appendingPathComponent(name)
                let now = await store.records(for: [url])[url]?.rating
                XCTAssertEqual(now, 5, "\(way): \(name)")
            }
            await store.waitForProof()          // the next round has a new file there
        }
    }
}

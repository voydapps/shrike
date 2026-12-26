//
//  SplitPairTests.swift
//  ShrikeEditTests
//
//  The rename of a RAW + JPEG pair fails half-way, and the first file can't go back: the lists, the message, the
//  history and the journal all follow where the files really are.
//

import XCTest
import os
@testable import ShrikeCore
@testable import ShrikeIO
@testable import ShrikeEdit

final class SplitPairTests: XCTestCase {

    private var dir: URL!, store: BackupStore!
    /// Journal entries that were there before the test.
    private var before = Set<UUID>()
    private var entries: [RenameJournalEntry] { RenameJournal.shared.pending().filter { !before.contains($0.id) } }

    override func setUpWithError() throws {
        dir = TestScratch.directory.appendingPathComponent("Split-\(UUID().uuidString)", isDirectory: true).resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        store = BackupStore(root: dir.appendingPathComponent("_b"), retentionDays: { 30 }, maxBytes: { 0 })
        before = Set(RenameJournal.shared.pending().map(\.id))
    }
    override func tearDown() {
        FileOps.moveForTesting.withLock { $0 = nil }
        for entry in entries { RenameJournal.shared.end(entry.id) }
        try? FileManager.default.removeItem(at: dir)
        super.tearDown()
    }

    private func pair(_ stem: String) throws -> ImageGroup {
        let urls = ["jpg", "ORF"].map { dir.appendingPathComponent("\(stem).\($0)") }
        for url in urls { try Data("photo \(url.lastPathComponent)".utf8).write(to: url) }
        return try XCTUnwrap(ImageGrouping.group(urls, options: .default).first)
    }
    private func names() -> [String] { ((try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []).filter { !$0.hasPrefix("_") }.sorted() }
    /// No RAW can be renamed, and nothing gets the name of `stuck` back.
    private func refuse(_ stuck: @escaping @Sendable (URL) -> Bool) {
        FileOps.moveForTesting.withLock { $0 = { from, to in
            if from.pathExtension == "ORF" || stuck(from) { throw POSIXError(.EACCES) }
            try FileManager.default.moveItem(at: from, to: to)
        } }
    }
    private func ops() -> FileOps { FileOps(metadata: nil, backups: store, watchers: nil) }

    func testARenameTellsWhereTheFirstFileIs() async throws {
        for goesBack in [true, false] {
            let photo = try pair("x"), o = ops()
            _ = await store.deleteAll()
            try await store.backup(photo.primary, reason: .save)
            refuse { !goesBack && $0.lastPathComponent == "new.jpg" }
            let moved = OSAllocatedUnfairLock(initialState: [String]())
            let observer = NotificationCenter.default.addObserver(forName: FileOps.didChangeNotification, object: o, queue: nil) { note in
                let change = note.userInfo?[FileOps.changeKey] as? FileOpsChange
                moved.withLock { $0 += change?.moved.map { "\($0.from.lastPathComponent) > \($0.to.lastPathComponent)" } ?? [] }
            }
            defer { NotificationCenter.default.removeObserver(observer) }
            do { _ = try await o.rename(photo, toStem: "new"); XCTFail("must say so") } catch {
                XCTAssertEqual(error.localizedDescription, "You don't have permission to change “x.ORF”." + (goesBack ? "" : " “x.jpg” is now “new.jpg”."))
            }
            XCTAssertEqual(names(), goesBack ? ["x.ORF", "x.jpg"] : ["new.jpg", "x.ORF"])
            XCTAssertEqual(moved.withLock { $0 }, goesBack ? [] : ["x.jpg > new.jpg"], "what the lists are told")
            let history = await store.records(for: dir.appendingPathComponent(goesBack ? "x.jpg" : "new.jpg")).count
            XCTAssertEqual(history, 1)
            for name in names() { try FileManager.default.removeItem(at: dir.appendingPathComponent(name)) }
        }
    }

    /// Batch sets a pair aside, and its JPEG is stuck under the temporary name. The run says so and touches the rest of
    /// the pair no more, the entry stays, and the next launch gives the name back.
    func testABatchLeavesTheEntryOfAStuckPhoto() async throws {
        for launchFinds in ["the name free", "the name taken"] {
            let one = try pair("p1"), two = try pair("p2"), runner = BatchRunner(fileOps: ops(), backups: store)
            refuse { $0.lastPathComponent.contains("shrike-tmp-") }
            var result: BatchResult?
            for try await p in runner.run(BatchPlan(items: [one, two], rename: try RenameTemplate(parsing: "p{counter:0}", counterStart: 2), output: .inPlace)) {
                if let r = p.result { result = r }
            }
            let left = names(), temp = try XCTUnwrap(left.first { $0.contains("shrike-tmp-") })
            XCTAssertEqual(left.filter { $0 != temp }, ["p1.ORF", "p1.jpg", "p2.ORF"], "nothing of the pairs is split further")
            let rows = try XCTUnwrap(result).items.map { item -> String in
                if case .failed(let error) = item.outcome { return error.localizedDescription }
                return "\(item.outcome)"
            }
            XCTAssertEqual(rows.last, "You don't have permission to change “p2.ORF”. “p2.jpg” is now “\(temp)”. At the next launch Shrike gives it its old name back, if that is free.")
            XCTAssertEqual(result?.items.last?.finalURL?.lastPathComponent, temp)
            XCTAssertEqual(result?.doneCount, 0)
            XCTAssertEqual(entries.count, 1, "the next launch has to know it")
            let retry = runner.retryPlan(for: try XCTUnwrap(result), original: BatchPlan(items: [one, two], rename: try RenameTemplate(parsing: "p{counter:0}", counterStart: 2), output: .inPlace))
            XCTAssertEqual(retry.items, [one], "Review Remaining would rename the JPEG alone")

            FileOps.moveForTesting.withLock { $0 = nil }
            if launchFinds == "the name taken" { try Data("somebody".utf8).write(to: dir.appendingPathComponent("p2.jpg")) }
            let report = await ops().recoverRenames(journal: .shared, startedBefore: Date().addingTimeInterval(5))
            if launchFinds == "the name free" {
                XCTAssertEqual(report.restored.map(\.lastPathComponent), ["p2.jpg"])
                XCTAssertEqual(names(), ["p1.ORF", "p1.jpg", "p2.ORF", "p2.jpg"])
                XCTAssertEqual(entries.count, 0)
            } else {
                XCTAssertEqual(report.needsAttention.map(\.temporary.lastPathComponent), [temp])
            }
            for entry in entries { RenameJournal.shared.end(entry.id) }
            for name in names() { try FileManager.default.removeItem(at: dir.appendingPathComponent(name)) }
        }
    }

    /// The same in Undo of a Batch, which goes back through the temporary name.
    func testBatchUndoLeavesTheEntryOfAStuckPhoto() async throws {
        let runner = BatchRunner(fileOps: ops(), backups: store), plan = BatchPlan(items: [try pair("p1"), try pair("p2")], rename: try RenameTemplate(parsing: "p{counter:0}", counterStart: 2), output: .inPlace)
        var result: BatchResult?
        for try await p in runner.run(plan) { if let r = p.result { result = r } }
        XCTAssertEqual(names(), ["p2.ORF", "p2.jpg", "p3.ORF", "p3.jpg"])
        refuse { $0.lastPathComponent.contains("shrike-tmp-") }
        do { _ = try await runner.undo(try XCTUnwrap(result)); XCTFail("must say so") } catch {
            let temp = try XCTUnwrap(names().first { $0.contains("shrike-tmp-") })
            XCTAssertEqual(error.localizedDescription, "You don't have permission to change “p3.ORF”. “p3.jpg” is now “\(temp)”.")
        }
        XCTAssertEqual(entries.count, 1)
        FileOps.moveForTesting.withLock { $0 = nil }
        _ = await ops().recoverRenames(journal: .shared, startedBefore: Date().addingTimeInterval(5))
        XCTAssertEqual(names(), ["p2.ORF", "p2.jpg", "p3.ORF", "p3.jpg"])
        XCTAssertEqual(entries.count, 0)
    }

    /// RAW, JPEG and sidecar, and the one in the middle is stuck: its row names it, and Review Remaining leaves the photo alone.
    func testAStuckFileInTheMiddleIsKnownToo() async throws {
        let one = try pair("p1"), sidecar = dir.appendingPathComponent("p2.xmp")
        try Data("photo p2.xmp".utf8).write(to: sidecar)
        let two = try XCTUnwrap(ImageGrouping.group(try pair("p2").allURLs + [sidecar], options: .default).first)
        XCTAssertEqual(two.allURLs.map(\.pathExtension), ["jpg", "ORF", "xmp"])
        FileOps.moveForTesting.withLock { $0 = { from, to in
            if from.pathExtension == "xmp" || (from.pathExtension == "ORF" && from.lastPathComponent.contains("shrike-tmp-")) { throw POSIXError(.EACCES) }
            try FileManager.default.moveItem(at: from, to: to)
        } }
        let runner = BatchRunner(fileOps: ops(), backups: store)
        let plan = BatchPlan(items: [one, two], rename: try RenameTemplate(parsing: "p{counter:0}", counterStart: 2), output: .inPlace)
        var result: BatchResult?
        for try await p in runner.run(plan) { if let r = p.result { result = r } }
        let temp = try XCTUnwrap(names().first { $0.contains("shrike-tmp-") })
        XCTAssertTrue(temp.hasSuffix(".ORF"))
        XCTAssertEqual(result?.items.last?.finalURL?.lastPathComponent, temp)
        XCTAssertEqual(runner.retryPlan(for: try XCTUnwrap(result), original: plan).items, [one])
    }

    /// The JPEG of a pair is stuck, so its name is free. Another photo that gets it would be shown as one photo with the
    /// RAW that is still there, and be deleted with it.
    func testNobodyGetsTheFreeNameOfAStuckPair() async throws {
        for isSetAside in [false, true] {
            let single = dir.appendingPathComponent("p1.jpg"), other = dir.appendingPathComponent("p0.jpg")
            try Data("photo p1.jpg".utf8).write(to: single)
            if isSetAside { try Data("photo p0.jpg".utf8).write(to: other) }        // it wants p1, so p1 is set aside, too
            let two = try pair("p2"), stuckName = OSAllocatedUnfairLock(initialState: "")
            FileOps.moveForTesting.withLock { $0 = { from, to in
                if from.pathExtension == "ORF" { throw POSIXError(.EACCES) }
                if to.lastPathComponent == "p2.jpg", from.lastPathComponent == stuckName.withLock({ $0 }) { throw POSIXError(.EACCES) }
                if from.lastPathComponent == "p2.jpg" { stuckName.withLock { $0 = to.lastPathComponent } }
                try FileManager.default.moveItem(at: from, to: to)
            } }
            let runner = BatchRunner(fileOps: ops(), backups: store)
            let items = (isSetAside ? [ImageGroup(primary: other)] : []) + [ImageGroup(primary: single), two]
            var result: BatchResult?
            let plan = BatchPlan(items: items, rename: try RenameTemplate(parsing: "p{counter:0}", counterStart: isSetAside ? 1 : 2), output: .inPlace)
            for try await p in runner.run(plan) { if let r = p.result { result = r } }
            let temp = stuckName.withLock { $0 }
            XCTAssertTrue(names().contains(temp) && names().contains("p2.ORF"), "\(names())")
            XCTAssertFalse(names().contains("p2.jpg"), "nobody has the name")
            let row = try XCTUnwrap(result?.items.first { $0.source.primary == single })
            guard case .failed(let error) = row.outcome else { return XCTFail("\(row.outcome)") }
            XCTAssertTrue(error.localizedDescription.contains("A file named “p2.ORF” already exists."), error.localizedDescription)
            let there = try XCTUnwrap(names().first { (try? String(contentsOf: dir.appendingPathComponent($0), encoding: .utf8)) == "photo p1.jpg" })
            XCTAssertFalse(there.contains("shrike-tmp-"), "it has a real name: \(there)")
            // Review Remaining, twice: the stuck pair is not in that run, and its name is still not free.
            var last = try XCTUnwrap(result)
            for round in 1...2 {
                let retry = runner.retryPlan(for: last, original: plan)
                XCTAssertFalse(retry.items.contains(two))
                for try await p in runner.run(retry) { if let r = p.result { last = r } }
                XCTAssertFalse(names().contains("p2.jpg"), "Review Remaining, round \(round)")
            }
            FileOps.moveForTesting.withLock { $0 = nil }
            for entry in entries { RenameJournal.shared.end(entry.id) }
            for name in names() { try FileManager.default.removeItem(at: dir.appendingPathComponent(name)) }
        }
    }
}

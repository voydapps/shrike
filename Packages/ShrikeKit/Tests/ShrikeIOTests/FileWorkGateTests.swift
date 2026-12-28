//
//  FileWorkGateTests.swift
//  ShrikeIOTests
//
//  File operations call the rating store and the backup store while they hold the gate. Neither store may
//  wait for the gate, or nothing in the app would ever finish.
//

import XCTest
import os
@testable import ShrikeCore
@testable import ShrikeIO

final class FileWorkGateTests: XCTestCase {

    private var tmp: IOTempDir!
    override func setUp() { super.setUp(); tmp = IOTempDir("FileWorkGate") }
    override func tearDown() { tmp.cleanup(); super.tearDown() }

    /// Everything a file operation asks the stores, and what may run in them at that time (the proofs that
    /// are read in the background, a grid page), finishes while somebody else holds the gate.
    func testTheStoresNeverWaitForTheGate() async throws {
        let metadata = try MetadataStore(databaseURL: tmp.url.appendingPathComponent("db/m.sqlite"), writeFileAttributes: { true })
        let backups = BackupStore(root: tmp.url.appendingPathComponent("Backups"), retentionDays: { 30 }, maxBytes: { 0 })
        let photos = try (0..<80).map { try tmp.file("p\($0).jpg", "photo \($0)", in: "cam") }
        let a = photos[0], b = photos[1], copy = tmp.url.appendingPathComponent("cam/copy.jpg")
        try FileManager.default.copyItem(at: a, to: copy)

        await FileWorkGate.shared.enter(.backups)
        let done = expectation(description: "every store call came back")
        let steps = OSAllocatedUnfairLock(initialState: "start")
        let work = Task {
            func step(_ name: String) { steps.withLock { $0 = name } }
            step("rate"); try await metadata.setRating(3, for: photos); try await metadata.setFlag(true, for: a)
            step("read"); _ = await metadata.records(for: photos)
            step("willReplace"); try await metadata.willReplace(b)
            step("copyMetadata"); try await metadata.transfer(from: a, to: copy, mode: .copy)
            step("rekey"); try await metadata.transfer(from: b, to: b, mode: .move)
            step("headers"); _ = await metadata.cachedHeaders(for: [a: Date()])
            step("proof"); await metadata.waitForProof()
            step("backup"); let record = try await backups.backup(a, reason: .replace)
            step("noteWritten"); await backups.noteWritten(a)
            step("lookups"); _ = await backups.states(for: photos); _ = await backups.availability(for: a); _ = await backups.records(for: a)
            step("detach"); let aside = await backups.detachForReplace(chainAt: a, untilRestored: true)
            step("content"); _ = await backups.isContent(of: record, at: a); _ = await backups.keepUntilRestored(record)
            step("settle"); await backups.settleHeldUnderGate()
            step("clock"); await backups.startClock(chainAt: aside.aside)
            step("restore"); try FileManager.default.removeItem(at: a); _ = try await backups.restoreUnderGate(record)
            step("rekey chain"); _ = await backups.rekey(from: a, to: copy)
            step("clean up"); _ = await backups.reap(); _ = await backups.purge(olderThan: 30); _ = await backups.usage()
            step("held"); try await backups.backup(copy, reason: .replace)
            await backups.detachForReplace(chainAt: copy, untilRestored: true)
            try FileManager.default.removeItem(at: copy)
            let held = await backups.allRecords().filter { $0.heldFor != nil }.map(\.id)
            for file in try await backups.restoreHeldUnderGate(Array(held.suffix(1))) { await metadata.giveBack(FileRecord(rating: 4), at: file.url) }
            await backups.releaseHeld(held)
            step("done"); done.fulfill()
        }
        await fulfillment(of: [done], timeout: 30)
        XCTAssertEqual(steps.withLock { $0 }, "done", "stopped here")
        FileWorkGate.shared.leave()
        try await work.value
    }

    /// First come, first served, one at a time.
    func testTheGateLetsOneInAtATimeInOrder() async {
        let gate = FileWorkGate()
        let log = OSAllocatedUnfairLock(initialState: [Int]()), inside = OSAllocatedUnfairLock(initialState: 0)
        await gate.enter(.backups)
        var tasks: [Task<Void, Never>] = []
        for i in 0..<20 {
            tasks.append(Task {
                await gate.enter(.backups)
                XCTAssertEqual(inside.withLock { $0 += 1; return $0 }, 1)
                log.withLock { $0.append(i) }
                await Task.yield()
                inside.withLock { $0 -= 1 }
                gate.leave()
            })
            while gate.waitingCount < i + 1 { await Task.yield() }      // it is in the queue before the next one
        }
        gate.leave()
        for task in tasks { await task.value }
        XCTAssertEqual(log.withLock { $0 }, Array(0..<20))
    }

    /// What the interface can say while everything waits for one disk.
    func testTheGateSaysWhatItWaitsFor() async {
        let gate = FileWorkGate()
        XCTAssertNil(gate.status)
        let start = Date()
        await gate.enter(.move, at: URL(fileURLWithPath: "/Volumes/NAS/Photos/a.jpg"))
        XCTAssertEqual(gate.status?.work, .move)
        XCTAssertEqual(gate.status?.disk, "NAS")
        XCTAssertEqual(gate.status?.waiting, 0)
        let next = Task { await gate.enter(.save, at: URL(fileURLWithPath: "/Users/me/b.jpg")) }
        while gate.waitingCount < 1 { await Task.yield() }
        XCTAssertEqual(gate.status?.work, .move, "still the one that holds it")
        XCTAssertEqual(gate.status?.waiting, 1)
        let first = gate.status?.since ?? .distantPast
        gate.nowAt(URL(fileURLWithPath: "/Volumes/CARD/DCIM/a.jpg"))
        XCTAssertEqual(gate.status?.disk, "CARD", "the source's disk, when it is about to be deleted there")
        XCTAssertGreaterThanOrEqual(gate.status?.since ?? .distantPast, first)
        XCTAssertGreaterThanOrEqual(first, start)
        let handOver = Date()
        gate.leave()
        await next.value
        XCTAssertEqual(gate.status?.work, .save)
        XCTAssertNil(gate.status?.disk, "the Mac's own disk")
        XCTAssertEqual(gate.status?.file?.lastPathComponent, "b.jpg")
        XCTAssertGreaterThanOrEqual(gate.status?.since ?? .distantPast, handOver, "since it has the turn, not since it waits")
        gate.leave()
        XCTAssertNil(gate.status)
        gate.nowAt(URL(fileURLWithPath: "/Volumes/NAS/x"))
        XCTAssertNil(gate.status)
    }

    /// The real thing: a Trash call that hangs. Another window can read what it is.
    func testAHangingDiskIsNamedByTheFileItHoldsUp() async throws {
        let photo = try tmp.file("a.jpg", "photo", in: "cam")
        let hanging = expectation(description: "the disk hangs"), answer = DispatchSemaphore(value: 0)
        let bin = FakeTrash(folder: tmp.url.appendingPathComponent("_trash"))
        let ops = FileOps(metadata: nil, backups: nil, watchers: nil, trashItem: { hanging.fulfill(); answer.wait(); return try bin.trash($0) })
        let trash = Task { try await ops.trash([ImageGroup(primary: photo)]) }
        await fulfillment(of: [hanging], timeout: TestWait.limit)
        let status = FileWorkStatus.current
        XCTAssertEqual(status?.work, .trash)
        XCTAssertEqual(status?.file, photo)
        answer.signal()
        _ = try await trash.value
        XCTAssertNil(FileWorkStatus.current)
    }

    /// A cancelled operation that waits still gets its turn, and leaves the gate usable.
    func testACancelledWaiterDoesNotBlockTheOthers() async {
        let gate = FileWorkGate()
        await gate.enter(.backups)
        let cancelled = Task { await gate.enter(.backups); defer { gate.leave() }; return Task.isCancelled }
        while gate.waitingCount < 1 { await Task.yield() }
        cancelled.cancel()
        let next = Task { await gate.enter(.backups); gate.leave() }
        while gate.waitingCount < 2 { await Task.yield() }
        gate.leave()
        let sawCancel = await cancelled.value
        XCTAssertTrue(sawCancel)
        await next.value
        await gate.enter(.backups)
        gate.leave()
    }
}

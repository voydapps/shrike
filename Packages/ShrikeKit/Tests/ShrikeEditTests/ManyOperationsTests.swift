//
//  ManyOperationsTests.swift
//  ShrikeEditTests
//
//  Several windows and another app work in the same folders at random moments. Only one thing is
//  checked, because the order is never the same: every content that existed is still somewhere (in a
//  folder, in the Trash or in the backups), except what the other app itself wrote over. And every
//  photo that is still in a folder has its own stars and flag, also while other windows read and rate.
//  Set SHRIKE_RACE_ROUNDS and SHRIKE_RACE_SEED for a long run.
//

import XCTest
import os
@testable import ShrikeCore
@testable import ShrikeIO
@testable import ShrikeEdit

final class ManyOperationsTests: XCTestCase {

    private var tmp: EditTempDir!
    override func setUp() { super.setUp(); tmp = EditTempDir("ManyOperations") }
    override func tearDown() { tmp.cleanup(); super.tearDown() }

    /// SplitMix64: the same seed gives the same plan of a round (the interleaving still differs).
    private struct Dice: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
        mutating func roll(_ n: Int) -> Int { Int.random(in: 0..<n, using: &self) }
    }

    func testNoContentIsEverLostAndEveryPhotoKeepsItsStars() async throws {
        let env = ProcessInfo.processInfo.environment
        let rounds = env["SHRIKE_RACE_ROUNDS"].flatMap(Int.init) ?? 40
        var dice = Dice(state: env["SHRIKE_RACE_SEED"].flatMap(UInt64.init) ?? 20_261_223)
        var finished: [String: Int] = [:]
        for round in 0..<rounds {
            let done = try await self.round(round, &dice)
            for (key, n) in done { finished[key, default: 0] += n }
        }
        print("ManyOperations: \(rounds) rounds \(finished.sorted { $0.key < $1.key })")
        for kind in ["moved", "replaced", "undone", "failed"] { XCTAssertGreaterThan(finished[kind] ?? 0, 0, "\(kind): the rounds exercise it") }
    }

    private func round(_ round: Int, _ dice: inout Dice) async throws -> [String: Int] {
        let fm = FileManager.default
        let base = tmp.url.appendingPathComponent("r\(round)")
        let trashFolder = base.appendingPathComponent("trash"), dest = base.appendingPathComponent("dest")
        let sources = (0..<3).map { base.appendingPathComponent("src\($0)") }
        for folder in [trashFolder, dest] + sources { try fm.createDirectory(at: folder, withIntermediateDirectories: true) }
        // Two names in every folder, half of them a pair of files. Every content is unique, and so is its
        // size: these files have no camera data, so size and date are all the rating store has.
        let names = ["x.jpg", "x.MOV", "y.jpg"]
        let attributes = dice.roll(2) == 0
        let metadata = try MetadataStore(databaseURL: base.appendingPathComponent("db/m.sqlite"), writeFileAttributes: { attributes })
        var stars: [String: FileRecord] = [:]
        for folder in [dest] + sources {
            for name in names where name != "x.MOV" || dice.roll(2) == 0 {
                let url = folder.appendingPathComponent(name)
                let text = "\(round) \(folder.lastPathComponent) \(name) ".padding(toLength: 40 + stars.count, withPad: "-", startingAt: 0)
                try Data(text.utf8).write(to: url)
                let record = FileRecord(rating: max(0, dice.roll(8) - 2), flagged: dice.roll(3) == 0)      // some have none
                stars[text] = record
                if record.rating > 0 { try await metadata.setRating(record.rating, for: url) }
                if record.flagged { try await metadata.setFlag(true, for: url) }
            }
        }
        await metadata.waitForProof()
        let before = Set(Self.contents([dest] + sources))
        let hasTrash = dice.roll(3) == 0
        let slowBackup = UInt32(dice.roll(3000)), slowCopy = UInt32(dice.roll(3000))
        let s = BackupStore(root: base.appendingPathComponent("Backups"), retentionDays: { 30 }, maxBytes: { 0 }, now: { Date() },
                            copier: { usleep(slowBackup); try FileManager.default.copyItem(at: $0, to: $1) })
        _ = await s.totalBytes()
        func ops() -> FileOps {
            FileOps(metadata: metadata, backups: s, watchers: nil, trashItem: { url in
                guard hasTrash else { throw NSError(domain: NSCocoaErrorDomain, code: NSFeatureUnsupportedError) }
                let to = trashFolder.appendingPathComponent(UUID().uuidString)
                try FileManager.default.moveItem(at: url, to: to)
                return to
            }, copyFile: { usleep(slowCopy); try FileManager.default.copyItem(at: $0, to: $1) }, sameVolume: { _, _ in false })
        }
        let results = OSAllocatedUnfairLock(initialState: [String: Int]())
        let overwritten = OSAllocatedUnfairLock(initialState: Set<String>())
        let saved = OSAllocatedUnfairLock(initialState: Set<String>())       // the other app's versions count too
        @Sendable func count(_ key: String) { results.withLock { $0[key, default: 0] += 1 } }

        // Photos nobody moves, rated by another window all the time.
        let others = try (0..<4).map { i -> URL in
            let url = base.appendingPathComponent("other\(i).jpg")
            try Data("bystander \(round) \(i)".utf8).write(to: url)
            return url
        }
        let working = OSAllocatedUnfairLock(initialState: true)
        let grid = Task {       // the grid asks for the stars of every folder, over and over
            while working.withLock({ $0 }) {
                _ = await metadata.records(for: ([dest] + sources).flatMap { f in names.map { f.appendingPathComponent($0) } })
                try? await Task.sleep(for: .microseconds(300))
            }
        }
        let rating = Task {
            for n in 0..<20 { for url in others { try await metadata.setRating(1 + n % 5, for: url) } }
        }
        defer { working.withLock { $0 = false } }
        try await withThrowingTaskGroup(of: Void.self) { group in
            for (i, source) in sources.enumerated() {
                let ops = ops(), start = dice.roll(8000), think = dice.roll(4000)
                let what = dice.roll(6), undoes = dice.roll(2) == 0, cancels = dice.roll(5) == 0
                group.addTask {
                    try await Task.sleep(for: .microseconds(start))
                    let groups = ImageGrouping.group(names.map { source.appendingPathComponent($0) }.filter { FileOps.exists($0) }, options: .default)
                    if what == 0 {                                          // Batch renames in the shared folder
                        let photos = ImageGrouping.group(["x.jpg", "x.MOV", "y.jpg"].map { dest.appendingPathComponent($0) }.filter { FileOps.exists($0) }, options: .default)
                        let runner = BatchRunner(fileOps: ops, backups: s, metadata: metadata)
                        var result: BatchResult?
                        for try await p in runner.run(BatchPlan(items: photos, rename: try RenameTemplate(parsing: i == 0 ? "y" : "x"),
                                                                output: .inPlace, onConflict: .replace)) { if let r = p.result { result = r } }
                        count("batch")
                        if undoes, let result { _ = try? await runner.undo(result); count("undone") }
                        return
                    }
                    let stop = TransferStop()
                    let policy: ConflictPolicy = what == 1 ? .always(.keepBoth) : .ask { _ in
                        try? await Task.sleep(for: .microseconds(think))      // the question stays open for a while
                        return .replace
                    }
                    let stream = what == 2 ? ops.copy(groups, to: dest, conflicts: policy, stop: stop) : ops.move(groups, to: dest, conflicts: policy, stop: stop)
                    var last: FileOpProgress?
                    for try await p in stream { last = p; if cancels { stop.stop() } }
                    guard let last else { return }
                    for item in last.receipt.items { count(what == 2 ? "copied" : "moved"); if !item.replaced.isEmpty { count("replaced") } }
                    for _ in last.failures { count("failed") }
                    if undoes, !last.receipt.isEmpty { _ = try? await ops.undo(last.receipt); count("undone") }
                }
            }
            // Another app saves over a file (a new file at the name, or into the same one).
            let saves = (0..<dice.roll(3)).map { _ in
                (at: dice.roll(12_000), file: (sources + [dest])[dice.roll(4)].appendingPathComponent(names[dice.roll(3)]), atomic: dice.roll(2) == 0)
            }
            for (i, save) in saves.enumerated() {
                group.addTask {
                    try await Task.sleep(for: .microseconds(save.at))
                    // What is lost here is this app's own doing: read right before, and again as a safe guess.
                    guard let old = Self.read(save.file) else { return }
                    let new = "\(round) other app \(i) \(UUID().uuidString)".padding(toLength: 500 + 10 * i, withPad: "+", startingAt: 0)
                    if save.atomic { if Self.swap(new, into: save.file, overwritten) { saved.withLock { _ = $0.insert(new) } } }
                    else {
                        overwritten.withLock { _ = $0.insert(old) }
                        guard let h = FileHandle(forWritingAtPath: save.file.path) else { return }
                        if let was = Self.read(save.file) { overwritten.withLock { _ = $0.insert(was) } }
                        try? h.truncate(atOffset: 0); try? h.write(contentsOf: Data(new.utf8)); try? h.close()
                    }
                }
            }
            try await group.waitForAll()
        }

        working.withLock { $0 = false }
        await grid.value
        try await rating.value
        await metadata.waitForProof()

        let after = Set(Self.contents([dest, trashFolder, base.appendingPathComponent("Backups")] + sources))
        let lost = before.union(saved.withLock { $0 }).subtracting(after).subtracting(overwritten.withLock { $0 })
        XCTAssertEqual(lost, [], "round \(round) (Trash: \(hasTrash)): gone; \(results.withLock { $0 })")
        let hidden = ([dest] + sources).flatMap { (try? fm.contentsOfDirectory(atPath: $0.path)) ?? [] }.filter { $0.hasPrefix(".") }
        XCTAssertEqual(hidden, [], "round \(round): no hidden file is left")
        for folder in [dest] + sources {
            for name in try fm.contentsOfDirectory(atPath: folder.path) {
                let url = folder.appendingPathComponent(name)
                guard let text = Self.read(url), let want = stars[text] else { continue }      // the other app's
                let now = await metadata.records(for: [url])[url]
                XCTAssertEqual(now, want, "round \(round) (Trash: \(hasTrash), on the file: \(attributes)): stars of “\(text)” at \(folder.lastPathComponent)/\(name); \(results.withLock { $0 })")
            }
        }
        for url in others {
            let now = await metadata.records(for: [url])[url]?.rating
            XCTAssertEqual(now, 5, "round \(round): a photo nobody moved")
        }
        try? fm.removeItem(at: base)
        return results.withLock { $0 }
    }

    /// Swaps a new file in atomically and records exactly the content that went (RENAME_SWAP).
    private static func swap(_ text: String, into file: URL, _ overwritten: OSAllocatedUnfairLock<Set<String>>) -> Bool {
        let mine = file.deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("other-\(UUID().uuidString)")
        guard (try? Data(text.utf8).write(to: mine)) != nil else { return false }
        let worked = renamex_np(mine.path, file.path, UInt32(RENAME_SWAP)) == 0
        if worked, let old = read(mine) { overwritten.withLock { _ = $0.insert(old) } }
        try? FileManager.default.removeItem(at: mine)
        return worked
    }

    private static func read(_ url: URL) -> String? { (try? Data(contentsOf: url)).flatMap { String(data: $0, encoding: .utf8) } }

    private static func contents(_ folders: [URL]) -> [String] {
        folders.flatMap { folder in
            (FileManager.default.enumerator(at: folder, includingPropertiesForKeys: nil)?.compactMap { $0 as? URL } ?? [])
                .filter { $0.pathExtension != "json" }.compactMap(read)
        }
    }
}

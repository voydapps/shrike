import XCTest
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
@testable import ShrikeCore
@testable import ShrikeIO
@testable import ShrikeEdit

/// One table: what each action does to the stars and the flag of the photos it
/// touches, with "Store ratings and flags with the file" on and off. The real
/// export, rotate, backup and file code runs. Prints the table.
final class StarsBeforeAndAfterTests: XCTestCase {
    private let photoStars = FileRecord(rating: 5, flagged: true)
    private let sourceStars = FileRecord(rating: 2, flagged: false)
    private let none = FileRecord()
    private let crop = EditRecipe(operations: [.crop(CropRect(originX: 0, originY: 0, width: 0.5, height: 0.5))])

    /// One folder with its own store, backups and Trash.
    private struct World {
        let dir: URL
        let metadata: MetadataStore
        let backups: BackupStore
        let ops: FileOps
        var exporter: ImageExporter { ImageExporter(backupStore: backups, metadataStore: metadata) }
        func url(_ name: String) -> URL { dir.appendingPathComponent(name) }
        func stars(_ url: URL) async -> FileRecord { await metadata.records(for: [url])[url]! }
        func rate(_ url: URL, _ record: FileRecord) async throws {
            try await metadata.setRating(record.rating, for: url)
            try await metadata.setFlag(record.flagged, for: url)
            await metadata.waitForProof()
        }
    }

    private struct Row { let action: String; let checks: [(what: String, now: FileRecord, want: FileRecord)] }

    private func world(attributes: Bool, trash: Bool = true) throws -> World {
        let dir = TestScratch.directory.appendingPathComponent("stars-\(UUID().uuidString)", isDirectory: true)
        for sub in ["trash", "out", "db"] {
            try FileManager.default.createDirectory(at: dir.appendingPathComponent(sub), withIntermediateDirectories: true)
        }
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        let metadata = try MetadataStore(databaseURL: dir.appendingPathComponent("db/m.sqlite"),
                                         writeFileAttributes: { attributes })
        let backups = BackupStore(root: dir.appendingPathComponent("backups"), retentionDays: { 30 }, maxBytes: { 0 })
        let bin = dir.appendingPathComponent("trash")
        let ops = FileOps(metadata: metadata, backups: backups, watchers: nil, trashItem: { url in
            guard trash else { throw NSError(domain: NSCocoaErrorDomain, code: NSFeatureUnsupportedError) }
            let target = bin.appendingPathComponent("\(UUID().uuidString)-\(url.lastPathComponent)")
            try FileManager.default.moveItem(at: url, to: target)
            return target
        })
        return World(dir: dir, metadata: metadata, backups: backups, ops: ops)
    }

    /// Writes a new file, as a camera (date = capture time) or a tool (date now).
    private func shoot(_ url: URL, taken: String, exposure: Double, side: Int = 64, fromCamera: Bool = true,
                       plain: Bool = false) throws {
        try? FileManager.default.removeItem(at: url)
        let ctx = try XCTUnwrap(CGContext(data: nil, width: side, height: 48, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        let dest = try XCTUnwrap(CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(dest, try XCTUnwrap(ctx.makeImage()), plain ? nil : [kCGImagePropertyExifDictionary: [
            kCGImagePropertyExifDateTimeOriginal: taken, kCGImagePropertyExifExposureTime: exposure,
        ]] as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(dest))
        guard fromCamera else { return }
        let clock = DateFormatter()
        clock.locale = Locale(identifier: "en_US_POSIX")
        clock.dateFormat = "yyyy:MM:dd HH:mm:ss"
        let date = try XCTUnwrap(clock.date(from: taken))
        try FileManager.default.setAttributes([.creationDate: date, .modificationDate: date], ofItemAtPath: url.path)
    }

    private func ratedPhoto(_ w: World, _ name: String = "a.jpg") async throws -> URL {
        let url = w.url(name)
        try shoot(url, taken: "2021:03:04 05:06:07", exposure: 0.01)
        try await w.rate(url, photoStars)
        return url
    }

    private func drain(_ stream: AsyncThrowingStream<FileOpProgress, any Error>) async throws -> FileOpReceipt {
        var last: FileOpProgress?
        for try await step in stream { last = step }
        return try XCTUnwrap(last).receipt
    }

    private func check(_ rows: [Row], attributes: Bool, line: UInt = #line) {
        func text(_ r: FileRecord) -> String { "\(r.rating)/\(r.flagged ? "flag" : "-")" }
        for row in rows {
            for c in row.checks {
                print("STARS | \(row.action) | attributes \(attributes ? "on" : "off") | \(c.what) | \(text(c.now)) | want \(text(c.want))")
                XCTAssertEqual(c.now, c.want, "\(row.action), \(c.what), attributes \(attributes)", line: line)
            }
        }
    }

    // MARK: - One photo

    func testOnePhotoKeepsItsStars() async throws {
        for attributes in [false, true] {
            var rows: [Row] = []
            func add(_ action: String, _ w: World, _ url: URL) async {
                rows.append(Row(action: action, checks: [("photo", await w.stars(url), photoStars)]))
            }
            do {
                let w = try world(attributes: attributes), p = try await ratedPhoto(w)
                let record = try await w.exporter.export(recipe: crop, from: p, to: p, format: .jpeg)
                await add("save", w, p)
                let safety = try await w.backups.restore(try XCTUnwrap(record))
                await add("Undo of a save", w, p)
                try await w.backups.restore(try XCTUnwrap(safety))
                await add("Redo of a save", w, p)
                try await w.backups.revertToOriginal(p)
                await add("Revert to Original", w, p)
            }
            do {
                let w = try world(attributes: attributes), p = try await ratedPhoto(w)
                try await w.exporter.export(recipe: crop, from: p, to: p, format: .jpeg, preserveEXIF: false)
                await add("save without metadata", w, p)
            }
            do {
                let w = try world(attributes: attributes), p = try await ratedPhoto(w)
                let rotator = LosslessRotator(backupStore: w.backups)
                let turned = try await rotator.rotate(url: p, quarters: 1)
                await add("rotate", w, p)
                _ = try await rotator.undo(turned)
                await add("Undo of a rotate", w, p)
            }
            do {
                let w = try world(attributes: attributes), p = try await ratedPhoto(w)
                let renamed = try await w.ops.rename(ImageGroup(primary: p), toStem: "b")
                await add("rename", w, renamed.primary)
                let upper = try await w.ops.rename(renamed, toStem: "B")
                await add("rename, only upper case", w, upper.primary)
                let moved = try await drain(w.ops.move([upper], to: w.url("out"), conflicts: .always(.skip)))
                await add("move", w, w.url("out/B.jpg"))
                _ = try await w.ops.undo(moved)
                await add("Undo of a move", w, w.url("B.jpg"))
                let receipt = try await w.ops.trash([ImageGroup(primary: w.url("B.jpg"))])
                _ = try await w.ops.restore(receipt)
                await add("Trash and Put Back", w, w.url("B.jpg"))
            }
            do {
                let w = try world(attributes: attributes), p = try await ratedPhoto(w)
                _ = try await drain(w.ops.copy([ImageGroup(primary: p)], to: w.url("out"), conflicts: .always(.skip)))
                await add("copy, the original", w, p)
                await add("copy, the copy", w, w.url("out/a.jpg"))
            }
            do {
                // Turned, then a rename cut off at its temporary name, then the next launch.
                let w = try world(attributes: attributes), p = try await ratedPhoto(w)
                _ = try await LosslessRotator(backupStore: w.backups).rotate(url: p, quarters: 1)
                let temp = w.url("a shrike-tmp-ABCD1234.jpg")
                try FileManager.default.moveItem(at: p, to: temp)
                let journal = RenameJournal(directory: w.url("db"))
                journal.write(RenameJournalEntry(id: UUID(), created: .distantPast,
                    moves: [.init(original: p.path, temporary: temp.path)], pid: 999_999))
                let report = await w.ops.recoverRenames(journal: journal, startedBefore: Date().addingTimeInterval(10))
                XCTAssertEqual(report.restored.count, 1)
                await add("crash in a rename after a rotate", w, p)
            }
            do {
                let w = try world(attributes: attributes), p = try await ratedPhoto(w)
                try shoot(p, taken: "2021:03:04 05:06:07", exposure: 0.01, side: 200, fromCamera: false)
                await add("edit in another app", w, p)
                try shoot(p, taken: "2021:03:04 06:06:07", exposure: 0.01, side: 220, fromCamera: false)
                await add("time shifted by a tool", w, p)
                try shoot(p, taken: "2021:03:04 06:06:07", exposure: 0.01, side: 240, fromCamera: false)
                await add("time shifted, then edited", w, p)
            }
            do {
                let w = try world(attributes: attributes), p = try await ratedPhoto(w)
                try shoot(p, taken: "2024:05:06 07:08:09", exposure: 0.002, side: 90)
                rows.append(Row(action: "reused card name", checks: [("new photo", await w.stars(p), none)]))
                try shoot(p, taken: "2021:03:04 05:06:07", exposure: 0.01)
                await add("the old card again", w, p)
            }
            check(rows, attributes: attributes)
        }
    }

    // MARK: - Replace

    /// `v` is replaced by `a`. Both keep their own, whoever is rated.
    func testReplaceUndoAndRedo() async throws {
        // Plain: no camera data in either file, so only size and date tell them apart.
        for (attributes, plain) in [(false, false), (true, false), (false, true), (true, true)] {
            var rows: [Row] = []
            // The victim's row can be out of date: Shrike's rotate does not touch it.
            for (name, victim, source, turned) in [
                ("unrated photo over a rated one", photoStars, none, false),
                ("rated photo over a rated one", photoStars, sourceStars, false),
                ("rated photo over an unrated one", none, sourceStars, false),
                ("unrated photo over a rated, rotated one", photoStars, none, true),
            ] {
                func prepare(_ w: World) async throws -> (a: URL, v: URL) {
                    let a = w.url("a.jpg"), v = w.url("out/a.jpg")
                    try shoot(a, taken: "2024:05:06 07:08:09", exposure: 0.002, side: 90, plain: plain)
                    try shoot(v, taken: "2021:03:04 05:06:07", exposure: 0.01, plain: plain)
                    if source != none { try await w.rate(a, source) }
                    if victim != none { try await w.rate(v, victim) }
                    if turned { _ = try await LosslessRotator(backupStore: w.backups).rotate(url: v, quarters: 1) }
                    return (a, v)
                }
                do {
                    let w = try world(attributes: attributes), (a, v) = try await prepare(w)
                    let record = try await w.exporter.export(recipe: crop, from: a, to: v, format: .jpeg)
                    var checks = [("after", await w.stars(v), source)]
                    let safety = try await w.backups.restore(try XCTUnwrap(record))
                    checks.append(("after Undo", await w.stars(v), victim))
                    if attributes {
                        checks.append(("after Undo, on the file", FileAttributes.record(at: v), victim))
                    }
                    try await w.backups.restore(try XCTUnwrap(safety))
                    checks.append(("after Redo", await w.stars(v), source))
                    checks.append(("source", await w.stars(a), source))
                    rows.append(Row(action: "Save As, \(name)\(plain ? ", no camera data" : "")", checks: checks))
                }
                do {
                    let w = try world(attributes: attributes), (a, v) = try await prepare(w)
                    let runner = BatchRunner(fileOps: w.ops, backups: w.backups, metadata: w.metadata)
                    let plan = BatchPlan(items: [ImageGroup(primary: a)], convert: ConvertOptions(format: .jpeg), rotate: 1,
                                         output: .folder(w.url("out")), onConflict: .replace)
                    var last: BatchProgress?
                    for try await step in runner.run(plan) { last = step }
                    let result = try XCTUnwrap(last?.result)
                    var checks = [("after", await w.stars(v), source)]
                    _ = try await runner.undo(result)
                    checks.append(("after Undo", await w.stars(v), victim))
                    rows.append(Row(action: "Batch Replace, \(name)\(plain ? ", no camera data" : "")", checks: checks))
                }
                for (kind, trash) in [("Copy", true), ("Move", true), ("Copy", false), ("Move", false)] {
                    let w = try world(attributes: attributes, trash: trash), (a, v) = try await prepare(w)
                    let group = ImageGroup(primary: a)
                    let receipt = try await drain(kind == "Copy"
                        ? w.ops.copy([group], to: w.url("out"), conflicts: .always(.replace))
                        : w.ops.move([group], to: w.url("out"), conflicts: .always(.replace)))
                    let after = await w.stars(v)
                    _ = try await w.ops.undo(receipt)
                    let row = Row(action: "\(kind) with Replace\(trash ? "" : ", no Trash"), \(name)\(plain ? ", no camera data" : "")", checks: [
                        ("after", after, source), ("after Undo", await w.stars(v), victim),
                        ("source", await w.stars(a), source),
                    ])
                    rows.append(row)
                }
            }
            check(rows, attributes: attributes)
        }
    }
}

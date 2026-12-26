//
//  LongNameTempTests.swift
//  ShrikeEditTests
//
//  Review F9b: a rotate or a save on a file with a very long name still works; its temp name stays
//  under the 255-byte limit.
//

import XCTest
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
@testable import ShrikeCore
@testable import ShrikeIO
@testable import ShrikeEdit

final class LongNameTempTests: XCTestCase {

    func testRotateAndSaveWorkOnA240ByteName() async throws {
        let dir = TestScratch.directory.appendingPathComponent("LongNameTemp-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent(String(repeating: "n", count: 236) + ".jpg")      // 240 bytes
        let ctx = try XCTUnwrap(CGContext(data: nil, width: 40, height: 30, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        let dest = try XCTUnwrap(CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(dest, try XCTUnwrap(ctx.makeImage()), nil)
        XCTAssertTrue(CGImageDestinationFinalize(dest))
        let store = BackupStore(root: dir.appendingPathComponent("_b"), retentionDays: { 30 })
        _ = try await LosslessRotator(backupStore: store).rotate(url: url, quarters: 1)
        try await ImageExporter(backupStore: store).export(recipe: EditRecipe(operations: []), from: url, to: url, format: .jpeg)
        let left = (try FileManager.default.contentsOfDirectory(atPath: dir.path)).filter { $0 != "_b" }
        XCTAssertEqual(left, [url.lastPathComponent], "no temp file is left")
    }

    /// Everything that writes under a hidden name first, for every length up to the limit. The system adds letters of
    /// its own to the hidden name (ImageIO six), so that one has to stay well below 255 bytes.
    func testEveryLengthUpToTheLimitWorks() async throws {
        let dir = TestScratch.directory.appendingPathComponent("LongNames-\(UUID().uuidString)", isDirectory: true).resolvingSymlinksInPath()
        let fm = FileManager.default
        defer { try? fm.removeItem(at: dir) }
        for folder in ["a", "b", "c"] { try fm.createDirectory(at: dir.appendingPathComponent(folder), withIntermediateDirectories: true) }
        let ctx = try XCTUnwrap(CGContext(data: nil, width: 16, height: 8, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        let photo = dir.appendingPathComponent("p.jpg")
        let dest = try XCTUnwrap(CGImageDestinationCreateWithURL(photo as CFURL, UTType.jpeg.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(dest, try XCTUnwrap(ctx.makeImage()), nil)
        XCTAssertTrue(CGImageDestinationFinalize(dest))
        let bytes = try Data(contentsOf: photo)
        let store = BackupStore(root: dir.appendingPathComponent("_b"), retentionDays: { 30 }, maxBytes: { 0 })
        let ops = FileOps(metadata: nil, backups: store, watchers: nil,
                          trashItem: { _ in throw NSError(domain: NSCocoaErrorDomain, code: NSFeatureUnsupportedError) },
                          copyFile: { try FileManager.default.copyItem(at: $0, to: $1) }, sameVolume: { _, _ in false })
        var failed: [String] = []
        for (letter, size) in [("n", 1), ("\u{5199}", 3)] {
            for count in 190...255 where (count - 4) % size == 0 {
                let name = String(repeating: letter, count: (count - 4) / size) + ".jpg"
                XCTAssertEqual(name.utf8.count, count)
                let a = dir.appendingPathComponent("a/" + name), b = dir.appendingPathComponent("b"), c = dir.appendingPathComponent("c")
                try bytes.write(to: a)
                func step(_ what: String, _ body: () async throws -> Void) async {
                    do { try await body() } catch { failed.append("\(what) \(letter) \(count): \(error)".prefix(160) + "") }
                }
                func transfer(_ stream: AsyncThrowingStream<FileOpProgress, any Error>) async throws {
                    for try await p in stream { if let miss = p.failures.first { throw miss.error } }
                }
                await step("rotate") { try await LosslessRotator(backupStore: store).rotate(url: a, quarters: 1) }
                await step("save") { try await ImageExporter(backupStore: store).export(recipe: EditRecipe(operations: []), from: a, to: a, format: .jpeg) }
                await step("revert") { _ = try await store.revertToOriginal(a); XCTAssertEqual(try Data(contentsOf: a), bytes) }
                await step("copy") { try await transfer(ops.copy([ImageGroup(primary: a)], to: b, conflicts: .always(.skip))) }
                await step("replace") { try await transfer(ops.copy([ImageGroup(primary: a)], to: b, conflicts: .always(.replace))) }
                await step("move") { try await transfer(ops.move([ImageGroup(primary: a)], to: c, conflicts: .always(.skip))) }
                for folder in ["a", "b", "c"] {
                    let there = try fm.contentsOfDirectory(atPath: dir.appendingPathComponent(folder).path).map(\.utf8.count)
                    if there != (folder == "a" ? [] : [count]) { failed.append("\(letter) \(count): \(folder) has \(there)") }
                    for name in try fm.contentsOfDirectory(atPath: dir.appendingPathComponent(folder).path) { try fm.removeItem(at: dir.appendingPathComponent("\(folder)/\(name)")) }
                }
            }
        }
        XCTAssertEqual(failed, [])
    }

    func testARenameOfOnlyUpperAndLowerCaseWorksWithALongName() async throws {
        let dir = TestScratch.directory.appendingPathComponent("LongCase-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        for count in [200, 204, 240, 251] {
            let url = dir.appendingPathComponent(String(repeating: "n", count: count) + ".jpg"), stem = String(repeating: "N", count: count)
            try Data("photo".utf8).write(to: url)
            let renamed = try await FileOps(metadata: nil, backups: nil, watchers: nil).rename(ImageGroup(primary: url), toStem: stem)
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: dir.path), [stem + ".jpg"])
            try FileManager.default.removeItem(at: renamed.primary)
        }
    }

    /// Two photos swap their long names in a Batch: one waits under a temporary name, and Undo finds its way back.
    func testABatchSwapsLongNames() async throws {
        let fm = FileManager.default
        for (letter, count) in [("n", 180), ("n", 191), ("n", 235), ("n", 249), ("\u{5199}", 82)] {
            let dir = TestScratch.directory.appendingPathComponent("LongSwap-\(UUID().uuidString)", isDirectory: true)
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            defer { try? fm.removeItem(at: dir) }
            let long = String(repeating: letter, count: count)
            var urls: [URL] = []
            for n in 1...3 {
                let url = dir.appendingPathComponent("\(long)\(n).jpg")
                try Data("photo \(n)".utf8).write(to: url)
                urls.append(url)
            }
            let backups = BackupStore(root: dir.appendingPathComponent("_b"), retentionDays: { 30 })
            let runner = BatchRunner(fileOps: FileOps(metadata: nil, backups: backups, watchers: nil), backups: backups)
            let plan = BatchPlan(items: urls.map { ImageGroup(primary: $0) }, rename: try RenameTemplate(parsing: long + "{counter:0}", counterStart: 2), output: .inPlace)
            var result: BatchResult?
            for try await p in runner.run(plan) { if let r = p.result { result = r } }
            func photos() -> [String: String] {
                Dictionary(uniqueKeysWithValues: ((try? fm.contentsOfDirectory(atPath: dir.path)) ?? []).filter { !$0.hasPrefix("_") }.map {
                    (String($0.dropFirst(count)), (try? String(contentsOf: dir.appendingPathComponent($0), encoding: .utf8)) ?? "?")
                })
            }
            XCTAssertEqual(result?.doneCount, 3, "\(letter) \(count)")
            XCTAssertEqual(photos(), ["2.jpg": "photo 1", "3.jpg": "photo 2", "4.jpg": "photo 3"], "\(letter) \(count)")
            _ = try await runner.undo(try XCTUnwrap(result))
            XCTAssertEqual(photos(), ["1.jpg": "photo 1", "2.jpg": "photo 2", "3.jpg": "photo 3"], "\(letter) \(count): Undo")
        }
    }
}

//
//  LockedPhotoEditTests.swift
//  ShrikeEditTests
//
//  A photo that is locked in the Finder: turning it or saving over it is refused and leaves nothing behind; saving a
//  copy of it, alone or in a Batch, works, and that copy is a new photo without the lock.
//

import XCTest
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
@testable import ShrikeCore
@testable import ShrikeIO
@testable import ShrikeEdit

final class LockedPhotoEditTests: XCTestCase {

    private var dir: URL!, photo: URL!, bytes = Data()
    private var store: BackupStore!

    override func setUpWithError() throws {
        dir = TestScratch.directory.appendingPathComponent("LockedEdit-\(UUID().uuidString)", isDirectory: true)
        for folder in ["src", "out"] { try FileManager.default.createDirectory(at: dir.appendingPathComponent(folder), withIntermediateDirectories: true) }
        photo = dir.appendingPathComponent("src/a.jpg")
        let ctx = try XCTUnwrap(CGContext(data: nil, width: 40, height: 30, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        let dest = try XCTUnwrap(CGImageDestinationCreateWithURL(photo as CFURL, UTType.jpeg.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(dest, try XCTUnwrap(ctx.makeImage()), nil)
        XCTAssertTrue(CGImageDestinationFinalize(dest))
        bytes = try Data(contentsOf: photo)
        store = BackupStore(root: dir.appendingPathComponent("_b"), retentionDays: { 30 }, maxBytes: { 0 })
        XCTAssertEqual(chflags(photo.path, UInt32(UF_IMMUTABLE)), 0)
    }
    override func tearDown() {
        _ = chflags(photo.path, 0)
        try? FileManager.default.removeItem(at: dir)
        super.tearDown()
    }

    private func names(_ folder: String) -> [String] { ((try? FileManager.default.contentsOfDirectory(atPath: dir.appendingPathComponent(folder).path)) ?? []).sorted() }
    private func untouched(_ what: String, line: UInt = #line) async throws {
        XCTAssertEqual(try Data(contentsOf: photo), bytes, what, line: line)
        XCTAssertNotEqual(FileOps.lock(of: photo), 0, "\(what): still locked", line: line)
        XCTAssertEqual(names("src"), ["a.jpg"], "\(what): no hidden file", line: line)
        _ = await store.deleteAll()
        XCTAssertEqual(names("_b"), [], "\(what): what was kept can be deleted", line: line)
    }

    func testTurnAndSaveInPlaceAreRefusedAndLeaveNothing() async throws {
        do { _ = try await LosslessRotator(backupStore: store).rotate(url: photo, quarters: 1); XCTFail("turned") } catch {
            XCTAssertEqual(error.localizedDescription, "“a.jpg” is locked. Unlock it in the Finder first (File > Get Info).")
        }
        try await untouched("turn")
        do {
            try await ImageExporter(backupStore: store).export(recipe: EditRecipe(operations: []), from: photo, to: photo, format: .jpeg)
            XCTFail("saved")
        } catch {
            XCTAssertEqual(error.localizedDescription, "“a.jpg” is locked. Unlock it in the Finder first (File > Get Info).")
        }
        try await untouched("save")
    }

    func testSavingACopyWorks() async throws {
        let copy = dir.appendingPathComponent("out/copy.jpg")
        try await ImageExporter(backupStore: store).export(recipe: EditRecipe(operations: []), from: photo, to: copy, format: .jpeg)
        XCTAssertEqual(names("out"), ["copy.jpg"])
        XCTAssertEqual(FileOps.lock(of: copy), 0)
        try await untouched("copy")
    }

    func testABatchIntoAFolderWorks() async throws {
        let runner = BatchRunner(fileOps: FileOps(metadata: nil, backups: store, watchers: nil), backups: store)
        let plan = BatchPlan(items: [ImageGroup(primary: photo)], resize: ResizeOptions(mode: .longEdge, value: 20), output: .folder(dir.appendingPathComponent("out")))
        var last: BatchResult?
        for try await p in runner.run(plan) { if let r = p.result { last = r } }
        XCTAssertEqual(last?.doneCount, 1)
        XCTAssertEqual(names("out"), ["a.jpg"])
        XCTAssertEqual(FileOps.lock(of: dir.appendingPathComponent("out/a.jpg")), 0)
        try await untouched("batch")
    }
}

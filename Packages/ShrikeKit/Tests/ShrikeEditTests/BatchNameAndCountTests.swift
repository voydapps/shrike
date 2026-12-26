//
//  BatchNameAndCountTests.swift
//  ShrikeEditTests
//
//  Batch: a name a photo of the same batch keeps is not free, lost backup information is counted for
//  every kind of batch, and errors are readable.
//

import XCTest
import UniformTypeIdentifiers
import os
@testable import ShrikeCore
@testable import ShrikeIO
@testable import ShrikeEdit

final class BatchNameAndCountTests: XCTestCase {

    private var tmp: EditTempDir!
    private var backups: BackupStore!

    override func setUp() {
        super.setUp()
        tmp = EditTempDir("BatchNameAndCount")
        backups = BackupStore(root: tmp.url.appendingPathComponent("backups"), retentionDays: { -1 })
    }
    override func tearDown() {
        setBackupFoldersWritable(tmp.url.appendingPathComponent("backups"), true)
        tmp.cleanup()
        super.tearDown()
    }

    private func photo(_ name: String, width: Int = 40) throws -> ImageGroup {
        let url = tmp.url.appendingPathComponent(name)
        try PixelTestKit.write(PixelTestKit.quadrantImage(width: width, height: 20), to: url, type: .jpeg, orientation: 1, quality: 0.9)
        return ImageGroup(primary: url)
    }
    private func names() -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: tmp.url.path)) ?? []).filter { $0.hasSuffix(".jpg") }.sorted()
    }
    private func run(_ runner: BatchRunner, _ plan: BatchPlan) async throws -> BatchResult {
        var last: BatchResult?
        for try await p in runner.run(plan) { if let r = p.result { last = r } }
        return try XCTUnwrap(last)
    }

    // MARK: Names

    func testKeepBothAddsTwoWhenAPhotoOfTheBatchKeepsTheName() async throws {
        let items = [try photo("a.jpg"), try photo("trip.jpg", width: 60)]
        let runner = BatchRunner(fileOps: FileOps(metadata: nil, backups: backups, watchers: nil), backups: backups)
        let plan = BatchPlan(items: items, rename: try RenameTemplate(parsing: "trip"), output: .inPlace, onConflict: .keepBoth)
        let rows = await runner.preview(plan)
        XCTAssertEqual(rows.map(\.outputName), ["trip 2.jpg", "trip.jpg"], "the preview shows what the run does")
        let result = try await run(runner, plan)
        XCTAssertTrue(result.items.allSatisfy(\.isDone), "\(result.items.map(\.outcome))")
        XCTAssertEqual(names(), ["trip 2.jpg", "trip.jpg"])
        XCTAssertEqual(BatchRunner.Header(tmp.url.appendingPathComponent("trip.jpg"))?.displaySize.width, 60, "the photo that kept its name")
    }

    /// Replace never removes a photo of the batch, also when that photo keeps its name.
    func testReplaceNeverRemovesAPhotoOfTheBatchThatStays() async throws {
        let items = [try photo("a.jpg"), try photo("trip.jpg", width: 60)]
        let runner = BatchRunner(fileOps: FileOps(metadata: nil, backups: backups, watchers: nil), backups: backups)
        let result = try await run(runner, BatchPlan(items: items, rename: try RenameTemplate(parsing: "trip"),
                                                     output: .inPlace, onConflict: .replace))
        XCTAssertTrue(result.items.allSatisfy(\.isDone), "\(result.items.map(\.outcome))")
        XCTAssertEqual(names(), ["trip 2.jpg", "trip.jpg"])
    }

    /// A name taken during the run stays a failure (Review Remaining offers those again) with a plain text.
    func testANameTakenDuringTheRunIsSaidPlainly() {
        guard case .failed(let error) = BatchRunner.outcome(for: FileOpsError.invalidName(.nameTaken(URL(fileURLWithPath: "/a/b.jpg")))) else {
            return XCTFail("not offered again")
        }
        XCTAssertEqual(error.localizedDescription, "A file named “b.jpg” already exists.")
    }

    func testAFullDiskIsRecognizedInAFileError() {
        let full = FileOps.map(POSIXError(.ENOSPC), url: URL(fileURLWithPath: "/a/b.jpg"))
        for error in [full, .backupFailed(URL(fileURLWithPath: "/a/b.jpg"), reason: "insufficientSpace(volumeName: \"Mac\")")] {
            guard case .skipped(.diskFull) = BatchRunner.outcome(for: error) else { return XCTFail("\(error)") }
        }
    }

    // MARK: Lost backup information

    func testRotateAndRenameCountsBackupsThatCouldNotBeSaved() async throws {
        let root = tmp.url.appendingPathComponent("backups")
        let runner = BatchRunner(fileOps: FileOps(metadata: nil, backups: backups, watchers: nil), backups: backups,
                                 phaseCheckpoint: { phase, _ in
            if phase == .rename { setBackupFoldersWritable(root, false) }        // the rotate's record can't follow the rename
        })
        var plan = BatchPlan(items: [try photo("a.jpg")], rename: try RenameTemplate(parsing: "b"), output: .inPlace)
        plan.rotate = 1
        let result = try await run(runner, plan)
        XCTAssertEqual(names(), ["b.jpg"])
        XCTAssertEqual(result.backupsNotSaved, 1)
    }

    // MARK: Rotate errors

    func testRotateErrorsAreReadable() async throws {
        for error in [LosslessRotateError.unsupportedFormat, .sourceMissing, .backupFailed(underlying: "copyFailed(underlying: \"x\")"),
                      .backupFailed(underlying: "insufficientSpace(volumeName: \"Mac\")"),
                      .atomicReplaceFailed(underlying: "Error Domain=x"), .transformFailed(underlying: "unknown")] {
            let sentence = error.localizedDescription, reason = (error as any Error as? LocalizedError)?.failureReason ?? ""
            XCTAssertTrue(sentence.hasSuffix(".") && !reason.isEmpty && !reason.hasSuffix("."), "\(sentence) | \(reason)")
            for word in ["LosslessRotateError", "underlying", "Error Domain", "insufficientSpace"] {
                XCTAssertFalse((sentence + reason).contains(word), sentence)
            }
        }
    }

    func testRotateInAFolderWithoutWritePermissionSaysSo() async throws {
        let group = try photo("a.jpg")
        let folder = tmp.url
        try FileManager.default.createDirectory(at: folder.appendingPathComponent("backups"), withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: folder.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder.path) }
        do { _ = try await LosslessRotator(backupStore: backups).rotate(url: group.primary, quarters: 1); XCTFail("no permission") } catch {
            XCTAssertEqual((error as? LocalizedError)?.failureReason, "you don't have permission")
        }
    }
}

/// Every record folder of the store (their parents stay as they are).
private func setBackupFoldersWritable(_ root: URL, _ on: Bool) {
    let fm = FileManager.default
    for day in (try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? [] {
        for entry in (try? fm.contentsOfDirectory(at: day, includingPropertiesForKeys: nil)) ?? [] {
            try? fm.setAttributes([.posixPermissions: on ? 0o755 : 0o555], ofItemAtPath: entry.path)
        }
    }
}

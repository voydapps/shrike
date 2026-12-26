//
//  DeleteAsSeenTests.swift
//  ShrikeIOTests
//
//  "Delete immediately" asks first. Only the photo the question was about is deleted.
//

import XCTest
import ShrikeCore
@testable import ShrikeIO

final class DeleteAsSeenTests: XCTestCase {

    private var tmp: IOTempDir!
    private let ops = FileOps(metadata: nil, backups: nil, watchers: nil)
    override func setUp() { super.setUp(); tmp = IOTempDir("DeleteAsSeen") }
    override func tearDown() { tmp.cleanup(); super.tearDown() }

    private func pair() throws -> ImageGroup {
        let urls = try ["x.jpg", "x.ORF", "x.xmp"].map { try tmp.file($0, "asked \($0)", in: "cam") }
        return try XCTUnwrap(ImageGrouping.group(urls, options: .default).first)
    }
    private var cam: URL { tmp.url.appendingPathComponent("cam") }
    private func contents() -> [String: String] {
        Dictionary(uniqueKeysWithValues: ((try? FileManager.default.contentsOfDirectory(atPath: cam.path)) ?? [])
            .map { ($0, readString(cam.appendingPathComponent($0)) ?? "?") })
    }
    private func assertRefused(_ group: ImageGroup, _ seen: PhotoStamp, _ label: String, line: UInt = #line) async {
        let before = contents()
        do { try await ops.deleteImmediately(group, asSeen: seen); XCTFail("\(label): deleted", line: line) } catch {
            XCTAssertEqual((error as? FileOpsError)?.failureReason, "it changed after the question was asked, so nothing was deleted", label, line: line)
        }
        XCTAssertEqual(contents(), before, "\(label): nothing is deleted", line: line)
    }

    func testThePhotoOfTheQuestionIsDeleted() async throws {
        let group = try pair()
        try await ops.deleteImmediately(group, asSeen: PhotoStamp(of: group))
        XCTAssertEqual(contents(), [:])
    }

    /// Another photo took the name of any one of the files, or another app saved one of them.
    func testAChangedOrReplacedFileStopsTheWholeDelete() async throws {
        for name in ["x.jpg", "x.ORF", "x.xmp"] {
            for replaced in [false, true] {
                let group = try pair(), seen = PhotoStamp(of: group), url = cam.appendingPathComponent(name)
                if replaced { try FileManager.default.removeItem(at: url) }
                try Data("another photo".utf8).write(to: url, options: replaced ? .atomic : [])
                await assertRefused(group, seen, "\(name), replaced \(replaced)")
            }
        }
    }

    /// Same size and date, another file: a copy of the same photo from the card is still not the one asked about.
    func testAnotherFileWithTheSameSizeAndDateIsNotDeleted() async throws {
        let url = try tmp.file("a.jpg", "same", in: "cam"), group = ImageGroup(primary: url), seen = PhotoStamp(of: group)
        let date = try XCTUnwrap(FileManager.default.attributesOfItem(atPath: url.path)[.modificationDate] as? Date)
        try FileManager.default.moveItem(at: url, to: tmp.url.appendingPathComponent("away.jpg"))
        try tmp.file("a.jpg", "SAME", in: "cam")
        try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: url.path)
        await assertRefused(group, seen, "same size and date")
    }

    /// A file of the group that was not there when the question was asked.
    func testAFileThatArrivedLaterStopsTheDelete() async throws {
        let jpeg = try tmp.file("x.jpg", "asked", in: "cam"), raw = cam.appendingPathComponent("x.ORF")
        let group = ImageGroup(primary: jpeg, companions: [.init(url: raw, kind: .raw)]), seen = PhotoStamp(of: group)
        try Data("arrived".utf8).write(to: raw)
        await assertRefused(group, seen, "arrived later")
    }

    /// A file somebody else deleted meanwhile is what the user wanted; the others still go.
    func testAFileThatIsGoneAlreadyIsNoProblem() async throws {
        let group = try pair(), seen = PhotoStamp(of: group)
        try FileManager.default.removeItem(at: cam.appendingPathComponent("x.ORF"))
        try await ops.deleteImmediately(group, asSeen: seen)
        XCTAssertEqual(contents(), [:])
        do { try await ops.deleteImmediately(group, asSeen: seen); XCTFail("nothing there") } catch {
            XCTAssertEqual(error as? FileOpsError, .notFound(group.primary))
        }
    }

    /// The question stays open while another window puts its photo at the name, on a disk without a Trash.
    func testAPhotoMovedThereWhileTheQuestionIsOpenStays() async throws {
        let backups = BackupStore(root: tmp.url.appendingPathComponent("Backups"), retentionDays: { 30 })
        let window = FileOps(metadata: nil, backups: backups, watchers: nil,
                             trashItem: { _ in throw NSError(domain: NSCocoaErrorDomain, code: NSFeatureUnsupportedError) })
        let group = ImageGroup(primary: try tmp.file("x.jpg", "asked", in: "cam")), seen = PhotoStamp(of: group)
        let other = ImageGroup(primary: try tmp.file("x.jpg", "another photo", in: "card"))
        for try await _ in window.move([other], to: cam, conflicts: .always(.replace)) {}
        await assertRefused(group, seen, "moved there")
        XCTAssertEqual(contents(), ["x.jpg": "another photo"])
    }
}

//
//  LongNameOnNetworkTests.swift
//  ShrikeEditTests
//
//  One SMB disk says "name too long" for names of 254 and 255 bytes and does the rename all the same, so a save took
//  the photo out of its folder. Such a photo is refused before anything is touched; and whatever the
//  reason, after a failed save the photo is at its place, or held in the backups.
//

import XCTest
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
@testable import ShrikeCore
@testable import ShrikeIO
@testable import ShrikeEdit

final class LongNameOnNetworkTests: XCTestCase {

    private var dir: URL!, store: BackupStore!, bytes = Data()
    private var folder: URL { dir.appendingPathComponent("photos") }
    private static let refused = "The name is too long to change the photo safely on a network disk. Rename it to a shorter name first."
    private static let heldText = "The disk took the photo out of its folder. It is safe in Shrike's backups: put it back with Kept Photos."

    override func setUpWithError() throws {
        dir = TestScratch.directory.appendingPathComponent("LongOnNetwork-\(UUID().uuidString)", isDirectory: true).resolvingSymlinksInPath()
        for name in ["photos", "other"] { try FileManager.default.createDirectory(at: dir.appendingPathComponent(name), withIntermediateDirectories: true) }
        store = BackupStore(root: dir.appendingPathComponent("_b"), retentionDays: { 30 }, maxBytes: { 0 })
        let ctx = try XCTUnwrap(CGContext(data: nil, width: 16, height: 8, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        let data = NSMutableData()
        let dest = try XCTUnwrap(CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(dest, try XCTUnwrap(ctx.makeImage()), nil)
        XCTAssertTrue(CGImageDestinationFinalize(dest))
        bytes = data as Data
    }
    override func tearDown() {
        FileOps.isOnNetworkForTesting.withLock { $0 = nil }
        FileOps.replaceForTesting.withLock { $0 = nil }
        FileOps.moveForTesting.withLock { $0 = nil }
        chmod(folder.path, 0o755)
        try? FileManager.default.removeItem(at: dir)
        super.tearDown()
    }

    private func photo(_ count: Int) throws -> URL {
        let url = folder.appendingPathComponent(String(repeating: "n", count: count - 4) + ".jpg")
        try bytes.write(to: url)
        return url
    }
    private func names() -> [String] { ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).sorted() }
    private func save(_ url: URL) async throws {
        try await ImageExporter(backupStore: store).export(recipe: EditRecipe(operations: []), from: url, to: url, format: .jpeg)
    }
    private func text(_ body: () async throws -> Void) async -> String? {
        do { try await body(); return nil } catch { return error.localizedDescription }
    }
    private func transfer(_ stream: AsyncThrowingStream<FileOpProgress, any Error>) async throws {
        for try await p in stream { if let miss = p.failures.first { throw miss.error } }
    }
    private func ops(sameDisk: Bool) -> FileOps {
        FileOps(metadata: nil, backups: store, watchers: nil,
                trashItem: { _ in throw NSError(domain: NSCocoaErrorDomain, code: NSFeatureUnsupportedError) },
                copyFile: { try FileManager.default.copyItem(at: $0, to: $1) }, sameVolume: { _, _ in sameDisk })
    }

    func testAVeryLongNameOnANetworkDiskIsRefusedBeforeAnythingIsTouched() async throws {
        FileOps.isOnNetworkForTesting.withLock { $0 = true }
        for count in [254, 255] {
            let url = try photo(count), group = ImageGroup(primary: url), other = dir.appendingPathComponent("other")
            let refused = Self.refused, store = self.store!
            // A history from before, for Revert.
            FileOps.isOnNetworkForTesting.withLock { $0 = false }
            try await save(url)
            let saved = try Data(contentsOf: url), kept = await store.records(for: url).count
            FileOps.isOnNetworkForTesting.withLock { $0 = true }
            var said: [String: String?] = [:]
            said["turn"] = await text { _ = try await LosslessRotator(backupStore: store).rotate(url: url, quarters: 1) }
            said["save"] = await text { try await save(url) }
            said["revert"] = await text { _ = try await store.revertToOriginal(url) }
            said["move on the disk"] = await text { try await transfer(ops(sameDisk: true).move([group], to: other, conflicts: .always(.replace))) }
            said["move to another disk"] = await text { try await transfer(ops(sameDisk: false).move([group], to: other, conflicts: .always(.replace))) }
            said["delete"] = await text { try await ops(sameDisk: true).deleteImmediately(group, asSeen: PhotoStamp(of: group)) }
            for (what, text) in said { XCTAssertEqual(text, refused, "\(what), \(count)") }
            let old = other.appendingPathComponent(url.lastPathComponent)
            try Data("old".utf8).write(to: old)
            let replaced = await text { try await transfer(ops(sameDisk: true).copy([group], to: other, conflicts: .always(.replace))) }
            XCTAssertEqual(replaced, refused)
            XCTAssertEqual(try Data(contentsOf: old), Data("old".utf8))
            XCTAssertEqual(names(), [url.lastPathComponent])
            XCTAssertEqual(try Data(contentsOf: url), saved)
            let after = await store.records(for: url).count
            XCTAssertEqual(after, kept, "no backup was made")
            for url in [url, old] { try FileManager.default.removeItem(at: url) }
        }
    }

    /// Also a new photo gets no such name.
    func testSaveAsUnderAVeryLongNewName() async throws {
        let url = try photo(20)
        for count in [253, 254] {
            let new = folder.appendingPathComponent(String(repeating: "m", count: count - 4) + ".jpg")
            FileOps.isOnNetworkForTesting.withLock { $0 = true }
            let said = await text { try await ImageExporter(backupStore: store).export(recipe: EditRecipe(operations: []), from: url, to: new, format: .jpeg) }
            XCTAssertEqual(said, count == 253 ? nil : "This name is too long for a network disk. Choose a shorter one.")
            XCTAssertEqual(names().count, 2, "\(count): no new file, and no hidden one")
        }
    }

    /// The new name counts too, and one byte less is fine; so is a disk of this Mac.
    func testTheLimit() async throws {
        FileOps.isOnNetworkForTesting.withLock { $0 = true }
        let short = try photo(20), o = ops(sameDisk: true)
        let said = await text { _ = try await o.rename(ImageGroup(primary: short), toStem: String(repeating: "m", count: 250)) }
        XCTAssertEqual(said, "This name is too long.")
        XCTAssertEqual(names(), [short.lastPathComponent])
        let long = try await o.rename(ImageGroup(primary: short), toStem: String(repeating: "m", count: 249))
        try await save(long.primary)
        FileOps.isOnNetworkForTesting.withLock { $0 = nil }
        let longest = try await o.rename(long, toStem: String(repeating: "m", count: 251))
        _ = try await LosslessRotator(backupStore: store).rotate(url: longest.primary, quarters: 1)
        XCTAssertEqual(names().map(\.utf8.count), [255])
    }

    /// The way out: a shorter name. The disk says "name too long" and does it; Shrike looks where the file is.
    func testALongNameCanBeRenamedToAShorterOne() async throws {
        FileOps.isOnNetworkForTesting.withLock { $0 = true }
        let long = String(repeating: "n", count: 250)
        // The last one: the second file fails, and the first can't go back either.
        for (works, goesBack) in [(true, true), (false, true), (false, false)] {
            let jpeg = try photo(254), raw = folder.appendingPathComponent(long + ".ORF")
            try Data("raw".utf8).write(to: raw)
            let store = self.store!
            _ = await store.deleteAll()                                    // the round before
            try await store.backup(jpeg, reason: .save)
            FileOps.moveForTesting.withLock { $0 = { from, to in
                // The second file of the pair does not get its new name; everything else works, with an error.
                if works || (to.lastPathComponent.utf8.count > 200 ? goesBack : from.pathExtension == "jpg") { try FileManager.default.moveItem(at: from, to: to) }
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(ENAMETOOLONG))
            } }
            let group = try XCTUnwrap(ImageGrouping.group([jpeg, raw], options: .default).first)
            let said = await text { _ = try await ops(sameDisk: true).rename(group, toStem: "short") }
            XCTAssertEqual(said, works ? nil : "The name is too long for this disk." + (goesBack ? "" : " “\(long).jpg” is now “short.jpg”."))
            let now = works ? ["short.ORF", "short.jpg"] : [long + ".ORF", (goesBack ? long : "short") + ".jpg"]
            XCTAssertEqual(names(), now)
            let history = await store.records(for: folder.appendingPathComponent(now[1])).count
            XCTAssertEqual(history, 1, "the history is with the photo")
            FileOps.moveForTesting.withLock { $0 = nil }
            for name in names() { try FileManager.default.removeItem(at: folder.appendingPathComponent(name)) }
        }
    }

    /// The disk is pulled in the middle of a save: nobody took the photo away. When the disk is back, so is the photo.
    func testADiskThatIsAwayAfterAFailedSaveIsSaidSo() async throws {
        let url = try photo(20), folder = self.folder, away = dir.appendingPathComponent("other/away"), store = self.store!
        FileOps.replaceForTesting.withLock { $0 = { _, _ in
            try FileManager.default.moveItem(at: folder, to: away)
            throw POSIXError(.EIO)
        } }
        let said = await text { try await save(url) }
        XCTAssertEqual(said, "The folder “photos” is not available. A copy of the photo as it was is in Shrike's backups.")
        var held = await store.heldPhotos().count
        XCTAssertEqual(held, 1, "it may be the only one")
        try FileManager.default.moveItem(at: away, to: folder)
        held = await store.heldPhotos().count
        XCTAssertEqual(held, 0, "the same photo is there: nothing to put back")
        let history = await store.records(for: url).count
        XCTAssertEqual(history, 1)
    }

    /// Something else goes wrong like this: "error", and the photo is not in its folder any more.
    func testAfterAFailedSaveThePhotoIsBackOrHeld() async throws {
        let away = dir.appendingPathComponent("other/away")
        for comesBack in [true, false] {
            for what in ["turn", "save", "revert", "undo of a turn"] {
                let url = try photo(20), folder = self.folder, store = self.store!
                let turned = try await LosslessRotator(backupStore: store).rotate(url: url, quarters: 1)     // a history
                let before = try Data(contentsOf: url)
                FileOps.replaceForTesting.withLock { $0 = { old, _ in
                    try FileManager.default.moveItem(at: old, to: away)
                    if !comesBack { chmod(folder.path, 0o555) }                    // nothing can be written there
                    throw NSError(domain: NSPOSIXErrorDomain, code: Int(ENAMETOOLONG))
                } }
                let said = await text {
                    switch what {
                    case "turn": _ = try await LosslessRotator(backupStore: store).rotate(url: url, quarters: 1)
                    case "save": try await save(url)
                    case "revert": _ = try await store.revertToOriginal(url)
                    default: _ = try await LosslessRotator(backupStore: store).undo(turned)
                    }
                }
                chmod(folder.path, 0o755)
                FileOps.replaceForTesting.withLock { $0 = nil }
                XCTAssertNotNil(said, what)
                let held = await store.heldPhotos()
                if comesBack {
                    XCTAssertNotEqual(said, Self.heldText, what)
                    XCTAssertEqual(held.count, 0, what)
                } else {
                    XCTAssertEqual(said, Self.heldText, what)
                    XCTAssertEqual(held.map(\.url), [url], what)
                    XCTAssertFalse(FileManager.default.fileExists(atPath: url.path), what)
                    _ = try await store.restoreHeld(held.map(\.id), ratings: nil)
                }
                XCTAssertEqual(try? Data(contentsOf: url), before, "\(what): as it was before")
                // Where nothing can be deleted the hidden file stays for the next clean-up of the folder.
                XCTAssertEqual(names().filter { comesBack || !$0.hasPrefix(".") }, [url.lastPathComponent], "\(what): and no hidden file")
                _ = try await store.revertToOriginal(url)
                XCTAssertEqual(try? Data(contentsOf: url), bytes, "\(what): Revert still knows the original")
                try FileManager.default.removeItem(at: away)
                try FileManager.default.removeItem(at: url)
                _ = await store.deleteAll()
            }
        }
    }
}

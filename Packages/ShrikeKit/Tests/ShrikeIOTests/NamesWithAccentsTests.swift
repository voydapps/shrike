//
//  NamesWithAccentsTests.swift
//  ShrikeIOTests
//
//  macOS lists names with the accents split off their letters, and a Korean letter in its parts: 9 bytes then
//  instead of 3. Disks and servers do not count like that, so such names are not too long.
//

import XCTest
import ShrikeCore
@testable import ShrikeIO

final class NamesWithAccentsTests: XCTestCase {

    private var tmp: IOTempDir!
    private var folder: URL!
    /// The last two are longer in the count of the Mac's disk than in bytes, and the other way round.
    private static let letters = ["Korean": "\u{D55C}", "Japanese": "\u{304C}", "Vietnamese": "\u{1EC7}", "Cyrillic": "\u{457}", "é": "\u{E9}", "m": "m",
                                  "Greek": "\u{390}", "bird": "\u{1F426}"]

    override func setUpWithError() throws {
        tmp = IOTempDir("Accents")
        folder = try tmp.dir("photos")
    }
    override func tearDown() {
        FileOps.isOnNetworkForTesting.withLock { $0 = nil }
        tmp.cleanup()
        super.tearDown()
    }

    private func ops() -> FileOps {
        FileOps(metadata: nil, backups: nil, watchers: nil,
                trashItem: { _ in throw NSError(domain: NSCocoaErrorDomain, code: NSFeatureUnsupportedError) },
                copyFile: { try FileManager.default.copyItem(at: $0, to: $1) }, sameVolume: { _, _ in false })
    }
    private func names(_ folder: URL) -> [String] { ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).sorted() }
    private func bytes(_ name: String) -> Int { name.precomposedStringWithCanonicalMapping.utf8.count }
    private func run(_ stream: AsyncThrowingStream<FileOpProgress, any Error>) async throws -> FileOpProgress {
        var last: FileOpProgress?
        for try await p in stream { last = p }
        return try XCTUnwrap(last)
    }

    func testUndoOfARenameTakesTheOldNameBack() async throws {
        for onNetwork in [false, true] {
            FileOps.isOnNetworkForTesting.withLock { $0 = onNetwork }
            for letter in ["Korean", "Japanese", "Vietnamese", "Cyrillic", "é"] {
                let stem = String(repeating: Self.letters[letter]!, count: 75)
                try tmp.file(stem + ".jpg", "photo", in: "photos")
                // As the browser has it, from the folder's list.
                let url = try XCTUnwrap(FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil).first), o = ops()
                let short = try await o.rename(ImageGroup(primary: url), toStem: "short")
                XCTAssertEqual(names(folder), ["short.jpg"])
                let back = try await o.rename(short, backToEarlierStem: url.deletingPathExtension().lastPathComponent)
                XCTAssertEqual(names(folder), [stem + ".jpg"], letter)
                try await o.deleteImmediately(back, asSeen: PhotoStamp(of: back))
                XCTAssertEqual(names(folder), [])
            }
        }
    }

    /// The longest name that is not refused is one the disk takes, also with its parts split off.
    func testWhatIsNotRefusedWorks() async throws {
        for (what, letter) in Self.letters {
            for isSplit in [false, true] {
                var photo = ImageGroup(primary: try tmp.file("x.jpg", "photo", in: "photos")), longest = 0
                let o = ops()
                for count in 1...252 {
                    let stem = String(repeating: letter, count: count)
                    let asGiven = isSplit ? stem.decomposedStringWithCanonicalMapping : stem
                    guard o.validate(stem: asGiven, for: photo) != .tooLong else { break }
                    photo = try await o.rename(photo, toStem: asGiven)
                    longest = count
                }
                let expected = ["Korean": 83, "Japanese": 83, "Vietnamese": 83, "Cyrillic": 125, "é": 125, "m": 251, "Greek": 83, "bird": 62]
                XCTAssertEqual(longest, expected[what], "\(what), split \(isSplit)")
                XCTAssertEqual(names(folder), [String(repeating: letter, count: longest) + ".jpg"])
                for name in names(folder) { try FileManager.default.removeItem(at: folder.appendingPathComponent(name)) }
            }
        }
    }

    /// Such a disk fails from 254 bytes on.
    func testTheLimitOnANetworkDisk() async throws {
        FileOps.isOnNetworkForTesting.withLock { $0 = true }
        let photo = ImageGroup(primary: try tmp.file("x.jpg", "photo", in: "photos")), o = ops()
        let korean = String(repeating: Self.letters["Korean"]!, count: 83), stem = korean.decomposedStringWithCanonicalMapping    // 249
        do { _ = try await o.rename(photo, toStem: stem + "m"); XCTFail("254 bytes") } catch {
            XCTAssertEqual(error.localizedDescription, "This name is too long.")
        }
        let long = try await o.rename(photo, toStem: stem)
        XCTAssertEqual(names(folder).map(bytes), [253])
        try await o.deleteImmediately(long, asSeen: PhotoStamp(of: long))
    }

    /// A copy whose name is taken gives up only the letters it must, and on a network disk one that works there.
    func testANameWithANumber() async throws {
        for (count, onNetwork, left) in [(40, false, 40), (40, true, 40), (83, false, 83), (83, true, 82)] {
            FileOps.isOnNetworkForTesting.withLock { $0 = onNetwork }
            let stem = String(repeating: Self.letters["Korean"]!, count: count).decomposedStringWithCanonicalMapping
            let source = try tmp.file(stem + ".jpg", "new", in: "photos"), dest = try tmp.dir("dest")
            try tmp.file(stem + ".jpg", "old", in: "dest")
            let last = try await run(ops().copy([ImageGroup(primary: source)], to: dest, conflicts: .always(.keepBoth)))
            XCTAssertNil(last.failures.first?.error)
            XCTAssertEqual(last.receipt.items.first?.result.primary.lastPathComponent, String(stem.prefix(left)) + " 2.jpg")
            XCTAssertEqual(names(dest).count, 2)
            for url in [source, dest] { try FileManager.default.removeItem(at: url) }
        }
    }

    /// Copies and moves make no names that Shrike could not undo, delete or change afterwards.
    func testNoNewNamesThatAreTooLongForANetworkDisk() async throws {
        for what in ["copy", "move", "move on one disk"] {
            for count in [253, 254, 255] {
                let source = try tmp.file(String(repeating: "n", count: count - 4) + ".jpg", "photo", in: "photos"), dest = try tmp.dir("dest")
                let raw = source.deletingPathExtension().appendingPathExtension("O"), group = ImageGroup(primary: raw, companions: [.init(url: source, kind: .raw)], primaryIsRAW: true)
                try Data("raw".utf8).write(to: raw)                        // its name still fits: nothing of the pair is copied
                let copied = CopyCount()
                let o = FileOps(metadata: nil, backups: nil, watchers: nil, trashItem: { _ in throw CocoaError(.featureUnsupported) },
                                copyFile: { copied.add(); try FileManager.default.copyItem(at: $0, to: $1) }, sameVolume: { _, _ in what.hasSuffix("disk") },
                                removeFile: { try FileManager.default.removeItem(at: $0) }, isOnNetwork: { !$0.path.hasSuffix("photos") })
                FileOps.isOnNetworkForTesting.withLock { $0 = true }
                let last = try await run(what == "copy" ? o.copy([group], to: dest, conflicts: .always(.skip)) : o.move([group], to: dest, conflicts: .always(.skip)))
                XCTAssertEqual(last.failures.first?.error.errorDescription, count < 254 ? nil
                    : what == "copy" ? "This name is too long for a network disk. Choose a shorter one."
                    // The test says "network" for both folders, so here the photo itself can't be moved.
                    : "The name is too long to change the photo safely on a network disk. Rename it to a shorter name first.", "\(what) \(count)")
                XCTAssertEqual(names(dest).count, count < 254 ? 2 : 0, "\(what) \(count)")
                XCTAssertEqual(names(folder).count, count < 254 && what != "copy" ? 0 : 2, "\(what) \(count)")
                if count > 253 { XCTAssertEqual(copied.count, 0, "\(what) \(count): refused first") }
                try? FileManager.default.removeItem(at: dest)
                for name in names(folder) { try FileManager.default.removeItem(at: folder.appendingPathComponent(name)) }
            }
        }
    }
}

private final class CopyCount: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    func add() { lock.withLock { value += 1 } }
    var count: Int { lock.withLock { value } }
}

import XCTest
@testable import ShrikeIO

/// A link named like a photo is listed only when it ends at a regular file.
final class FolderScannerLinkTests: XCTestCase {
    func testLinksToPipesDevicesAndNothingAreNotListed() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("links-\(UUID().uuidString)")
        let folder = root.appendingPathComponent("photos")
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        let real = root.appendingPathComponent("real.jpg")
        try Data([0xFF, 0xD8]).write(to: real)
        let pipe = root.appendingPathComponent("pipe")
        XCTAssertEqual(mkfifo(pipe.path, 0o600), 0)
        let links = ["good.jpg": real.path, "pipe.jpg": pipe.path, "device.jpg": "/dev/zero",
                     "gone.jpg": root.appendingPathComponent("missing").path]
        for (name, target) in links {
            try fm.createSymbolicLink(atPath: folder.appendingPathComponent(name).path,
                                      withDestinationPath: target)
        }
        // A link to a link ends at its final target.
        try fm.createSymbolicLink(atPath: folder.appendingPathComponent("chain.jpg").path,
                                  withDestinationPath: folder.appendingPathComponent("pipe.jpg").path)
        let listed = try FolderScanner.imageURLs(in: folder)
        XCTAssertEqual(listed.map(\.lastPathComponent), ["good.jpg"])
        let opened = try FolderScanner.imageURLs(in: folder,
                                                       including: folder.appendingPathComponent("pipe.jpg"))
        XCTAssertEqual(opened.map(\.lastPathComponent), ["good.jpg"])
    }
}

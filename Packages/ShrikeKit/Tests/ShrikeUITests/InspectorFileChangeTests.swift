//
//  InspectorFileChangeTests.swift
//  ShrikeUITests
//
//  The viewer's info panel follows the file: when another app rewrites the
//  shown photo, the File rows (size, dimensions) are read again.
//

import XCTest
import AppKit
import ImageIO
import UniformTypeIdentifiers
@testable import ShrikeUI
@testable import ShrikeCore
@testable import ShrikeIO

@MainActor
final class InspectorFileChangeTests: XCTestCase {

    private func writeJPEG(_ url: URL, side: Int, noise: Bool) throws {
        let ctx = try XCTUnwrap(CGContext(data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        for i in 0..<(noise ? 400 : 1) {
            ctx.setFillColor(CGColor(red: CGFloat(i % 7) / 7, green: CGFloat(i % 5) / 5, blue: CGFloat(i % 3) / 3, alpha: 1))
            ctx.fill(CGRect(x: (i * 37) % side, y: (i * 53) % side, width: side / 8, height: side / 8))
        }
        let dest = try XCTUnwrap(CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(dest, try XCTUnwrap(ctx.makeImage()), nil)
        XCTAssertTrue(CGImageDestinationFinalize(dest))
    }

    private func rows(_ viewer: ViewerWindow) -> [String: String] {
        Dictionary(uniqueKeysWithValues: viewer.contentRoot.inspectorPanel.modelForTesting.facts.file.map { ($0.label, $0.value) })
    }

    func testModifiedShownFileRefreshesInspectorFileRows() async throws {
        let root = TestScratch.directory.appendingPathComponent("shrike-insp-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("a.jpg")
        try writeJPEG(url, side: 64, noise: false)
        var services = ShrikeServices.makeDefault()
        services.backupStore = nil
        let viewer = ViewerWindow(groups: [ImageGroup(primary: url)], startIndex: 0, services: services)
        defer { viewer.close() }
        viewer.markDisplayedForTesting(0)
        viewer.contentRoot.inspectorPanel.headerReadsEnabled = true
        viewer.contentRoot.setCurrentURL(url)
        try await waitFor { self.rows(viewer)["Dimensions"]?.contains("64") == true }
        let before = rows(viewer)

        try writeJPEG(url, side: 512, noise: true)
        viewer.watchedFolderPath = root.standardizedFileURL.path
        viewer.handleFolderChange(FolderChange(modified: [url]), in: root)
        try await waitFor { self.rows(viewer)["Dimensions"]?.contains("512") == true }
        let after = rows(viewer)
        XCTAssertNotEqual(before["Size"], after["Size"], "the size row follows the file")
        XCTAssertTrue(after["Dimensions"]?.contains("512") == true)
    }

    /// The shown photo gets another name, and another photo gets its old one.
    func testThePanelFollowsARenameOfTheShownPhoto() async throws {
        let (viewer, dir, urls) = try stripViewer()
        defer { viewer.close(); try? FileManager.default.removeItem(at: dir) }
        try writeJPEG(urls[0], side: 512, noise: true)
        viewer.contentRoot.inspectorPanel.headerReadsEnabled = true
        viewer.contentRoot.setCurrentURL(urls[0])
        try await waitFor { self.rows(viewer)["Dimensions"]?.contains("512") == true }
        let to = dir.appendingPathComponent("x.jpg")
        try FileManager.default.moveItem(at: urls[0], to: to)
        try FileManager.default.moveItem(at: urls[1], to: urls[0])
        viewer.handleFolderChange(FolderChange(renamed: [.init(from: urls[0], to: to), .init(from: urls[1], to: urls[0])]), in: dir)
        XCTAssertEqual(viewer.contentRoot.inspectorPanel.modelForTesting.url, to)
        try await waitFor { self.rows(viewer)["Dimensions"]?.contains("512") == true }
    }

    /// `mv 4.jpg four.jpg; mv 3.jpg 4.jpg` with 4.jpg shown, seen by the real watcher: title,
    /// panel and picture are about one file, and a turn goes to that one.
    func testTitlePanelAndPictureAreOneFileAfterTwoRenames() async throws {
        for step in ["watcher", "drawn before the report"] { try await twoRenames(step) }
    }

    private func twoRenames(_ step: String) async throws {
        let dir = TestScratch.directory.appendingPathComponent("shrike-insp-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let urls = ["1", "2", "3", "4", "5"].map { dir.appendingPathComponent("\($0).jpg") }
        for (index, url) in urls.enumerated() { try writeJPEG(url, side: index == 3 ? 700 : 300, noise: true) }
        var services = ShrikeServices.makeDefault()
        services.backupStore = BackupStore(root: dir.appendingPathComponent(".backups"))
        let viewer = ViewerWindow(groups: urls.map { ImageGroup(primary: $0) }, startIndex: 3, services: services)
        defer { viewer.close() }
        viewer.contentRoot.inspectorPanel.headerReadsEnabled = true
        try await waitFor { viewer.subtitle.contains("700") && self.rows(viewer)["Dimensions"]?.contains("700") == true }
        try await Task.sleep(for: .milliseconds(700))   // on purpose: the watcher has told of the new files
        if step != "watcher" { viewer.stopWatching(); viewer.watchedFolderPath = dir.standardizedFileURL.path }
        let four = dir.appendingPathComponent("four.jpg")
        try FileManager.default.moveItem(at: urls[3], to: four)
        try FileManager.default.moveItem(at: urls[2], to: urls[3])
        if step != "watcher" {
            // A navigation was under way and has read the new file already.
            await viewer.navigation.decodeQueue.evict(url: urls[3])
            await viewer.navigate(to: 3)
            viewer.handleFolderChange(FolderChange(added: [four], removed: [urls[2]], modified: [urls[3]]), in: dir)
        }
        try await waitFor { viewer.groups.contains { $0.primary.lastPathComponent == "four.jpg" } && viewer.reportsInWorkForTesting == 0 && viewer.scansForTesting == 0 && viewer.navCoalescer.isIdle }
        // The watcher can tell of the two renames in one report or in two: then the window has
        // followed the photo to its new name. Either way everything is about one file.
        let shown = try XCTUnwrap(viewer.displayedItem?.shownURL), side = shown == four ? 700 : 300
        if step != "watcher" { XCTAssertEqual(shown, urls[3]) }
        XCTAssertEqual(viewer.title, shown.lastPathComponent, step)
        XCTAssertEqual((viewer.contentRoot.imageView.image?.width ?? 0) > 400, side == 700, step)
        try await waitFor { viewer.subtitle.contains("\(side)") && self.rows(viewer)["Dimensions"]?.contains("\(side)") == true }
        XCTAssertTrue(viewer.subtitle.contains("\(side)"), "\(step): \(viewer.subtitle)")
        XCTAssertEqual(viewer.headerPixelSizes[shown].map { Int($0.width) }, side, step)
        guard shown != four else { return }

        // The keys act on the photo that is drawn.
        let other = try Data(contentsOf: four)
        viewer.dispatch(.rotateRight)
        await viewer.waitForOrientationWrites()
        XCTAssertEqual(CGImageSourceCreateWithURL(urls[3] as CFURL, nil).flatMap { CGImageSourceCopyPropertiesAtIndex($0, 0, nil) as? [CFString: Any] }?[kCGImagePropertyOrientation] as? Int, 6, step)
        let bin = dir.appendingPathComponent(".bin")
        viewer.fileOps = FileOps(metadata: nil, backups: nil, watchers: nil, trashItem: { try FileManager.default.moveItem(at: $0, to: bin); return bin })
        viewer.dispatch(.deleteToTrash)
        await viewer.waitForPendingTrash()
        XCTAssertFalse(FileManager.default.fileExists(atPath: urls[3].path), step)
        XCTAssertEqual(try Data(contentsOf: four), other, step)
    }

    /// Two photos of 64 pixels, a watched folder that reports nothing by itself.
    private func stripViewer() throws -> (ViewerWindow, URL, [URL]) {
        let dir = TestScratch.directory.appendingPathComponent("shrike-insp-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let urls = ["a.jpg", "b.jpg"].map { dir.appendingPathComponent($0) }
        for url in urls { try SaveFlowTests.writeImage(url, type: .jpeg) }   // 16 x 8
        var services = ShrikeServices.makeDefault()
        services.backupStore = nil
        let viewer = ViewerWindow(groups: urls.map { ImageGroup(primary: $0) }, startIndex: 0, services: services)
        viewer.markDisplayedForTesting(0)
        viewer.stopWatching()
        viewer.watchedFolderPath = dir.standardizedFileURL.path
        return (viewer, dir, urls)
    }

    /// A turn for viewing only is not in the file: a rating written by another app is no reason to forget it.
    func testAReportKeepsTheSizeOfATurnedPhoto() async throws {
        let (viewer, dir, urls) = try stripViewer()
        defer { viewer.close(); try? FileManager.default.removeItem(at: dir) }
        try await waitFor { viewer.navCoalescer.isIdle && viewer.subtitle.contains("16 × 8") }
        viewer.dispatch(.rotateRight)
        try await waitFor { viewer.subtitle.contains("8 × 16") }
        viewer.sizeReadOf = nil     // the size came from the cache
        viewer.handleFolderChange(FolderChange(modified: [urls[0]]), in: dir)
        try await waitFor { viewer.reportsInWorkForTesting == 0 }
        for _ in 0..<20 { try await Task.sleep(for: .milliseconds(10)) }   // on purpose: a size read again would be here
        XCTAssertTrue(viewer.subtitle.contains("8 × 16"), viewer.subtitle)
        XCTAssertEqual(viewer.headerPixelSizes[urls[0]], CGSize(width: 8, height: 16))
    }

    /// A photo that is not shown gets another content under its name. The Browser may
    /// have its new thumbnail before the strip asks. A rating or tag asks for nothing.
    func testAStripCellFollowsTheContentOfItsFile() async throws {
        let (viewer, dir, urls) = try stripViewer()
        defer { viewer.close(); try? FileManager.default.removeItem(at: dir) }
        let strip = viewer.contentRoot.filmstripForTesting, services = viewer.services
        viewer.contentRoot.updateFilmstripNeighbors(urls.enumerated().map { ($0, FileImageSource(url: $1)) }, current: 0, services: services)
        func aspect() -> CGFloat { strip.cellAspectForTesting(url: urls[1])?.aspect ?? 0 }
        func lookups() async -> Int { let s = await services.thumbnailCache.statistics(); return s.memoryHits + s.diskHits + s.misses }
        try await waitFor { aspect() > 1.5 }
        for other in [false, true] {
            let to = try XCTUnwrap(CGImageDestinationCreateWithURL(urls[1] as CFURL, "public.jpeg" as CFString, 1, nil))
            CGImageDestinationAddImage(to, SaveFlowTests.image(width: other ? 30 : 8, height: 16), nil)
            XCTAssertTrue(CGImageDestinationFinalize(to))
            if other { for size in [48, 96, 144, 192] { _ = try await services.thumbnailCache.thumbnail(for: FileImageSource(url: URL(fileURLWithPath: urls[1].path)), maxPixelSize: size) } }
            if other { SwappedPhotos.announce([urls[1]]) } else { viewer.handleFolderChange(FolderChange(modified: [urls[1]]), in: dir) }
            try await waitFor { other ? aspect() > 1.5 : aspect() < 0.7 }
            // An earlier request can show the new picture first: wait until the
            // cell has asked for this content, or that ask lands after `before`.
            let now = await RealFile.read(urls[1]).stamp
            try await waitFor { strip.cellStampForTesting(url: urls[1]) == now }
            await strip.waitForThumbnailsForTesting()
        }
        try await waitFor { viewer.reportsInWorkForTesting == 0 }
        await strip.waitForThumbnailsForTesting()
        let before = await lookups()
        for url in urls { XCTAssertEqual(setxattr(url.path, "app.shrike.test", "5", 1, 0, 0), 0) }
        viewer.handleFolderChange(FolderChange(modified: urls), in: dir)
        try await waitFor { viewer.reportsInWorkForTesting == 0 }
        await strip.waitForThumbnailsForTesting()
        let after = await lookups()
        XCTAssertEqual(after, before)
    }

    private func waitFor(_ condition: @MainActor () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(8)
        while !condition(), Date() < deadline { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertTrue(condition(), "timed out")
    }
}

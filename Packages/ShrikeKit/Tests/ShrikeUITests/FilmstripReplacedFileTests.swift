//
//  FilmstripReplacedFileTests.swift
//  ShrikeUITests
//
//  A cell's picture is that of the file that has the name now, also when the
//  source's URL still remembers the date and size of the file before.
//

import AppKit
import ImageIO
import UniformTypeIdentifiers
import XCTest
@testable import ShrikeCore
@testable import ShrikeUI

@MainActor
final class FilmstripReplacedFileTests: XCTestCase {

    private var dir: URL!
    private var strip: FilmstripView!
    private var services: ShrikeServices!

    override func setUp() async throws {
        dir = TestScratch.directory.appendingPathComponent("shrike-stripreplaced-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        services = ShrikeServices.makeDefault()
        strip = FilmstripView()
        strip.setMode(.windowed)
        strip.frame = NSRect(x: 0, y: 0, width: 900, height: 100)
    }

    override func tearDown() async throws {
        strip = nil
        try? FileManager.default.removeItem(at: dir)
    }

    private func file(_ number: Int) -> URL { dir.appendingPathComponent("\(number).jpg", isDirectory: false) }

    /// A JPEG `width` x 40 with its own date.
    private func write(_ url: URL, width: Int, date: TimeInterval) throws {
        let context = try XCTUnwrap(CGContext(data: nil, width: width, height: 40, bitsPerComponent: 8, bytesPerRow: 0,
                                              space: CGColorSpaceCreateDeviceRGB(),
                                              bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        let data = NSMutableData()
        let destination = try XCTUnwrap(CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, try XCTUnwrap(context.makeImage()), nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        try (data as Data).write(to: url)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: date)], ofItemAtPath: url.path)
    }

    /// Shows the sources in the strip and waits for every picture.
    private func show(_ sources: [FileImageSource]) async {
        strip.updateNeighbors(sources.enumerated().map { (idx: $0.offset, source: $0.element as any ImageSource) },
                              current: 0, services: services)
        await strip.waitForThumbnailsForTesting()
    }

    private func aspect(_ url: URL) -> CGFloat { strip.cellAspectForTesting(url: url)?.aspect ?? 0 }

    func testANewCellShowsTheFileThatHasTheNameNow() async throws {
        let url = file(1)
        try write(url, width: 60, date: 1_000_000)
        let source = FileImageSource(url: url)
        await show([source])
        XCTAssertEqual(aspect(url), 1.5, accuracy: 0.01)

        await show([])
        try FileManager.default.removeItem(at: url)
        try write(url, width: 24, date: 2_000_000)
        XCTAssertEqual(source.mtime, Date(timeIntervalSince1970: 1_000_000), "the URL still remembers the old file")
        let before = await services.thumbnailCache.statistics()
        await show([source])
        let after = await services.thumbnailCache.statistics()

        XCTAssertEqual(after.memoryHits, before.memoryHits, "not the old file's thumbnail from memory")
        XCTAssertEqual(aspect(url), 0.6, accuracy: 0.01, "the picture of the new file")
        XCTAssertEqual(strip.cellStampForTesting(url: url), FileContentStamp.read(url))
    }

    func testAnUnchangedFileIsStillAMemoryHit() async throws {
        let url = file(1)
        try write(url, width: 60, date: 1_000_000)
        let source = FileImageSource(url: url)
        await show([source])
        await show([])
        let before = await services.thumbnailCache.statistics()
        await show([source])
        let after = await services.thumbnailCache.statistics()
        XCTAssertEqual(after.memoryHits - before.memoryHits, 1)
        XCTAssertEqual(after.misses, before.misses)
    }

    /// The cell stays, the file is replaced, the report asks again.
    func testAKeptCellAsksAgainForAReplacedFile() async throws {
        let url = file(1)
        try write(url, width: 60, date: 1_000_000)
        await show([FileImageSource(url: url)])

        try FileManager.default.removeItem(at: url)
        try write(url, width: 24, date: 2_000_000)
        await strip.reloadChangedThumbnails(services: services)
        await strip.waitForThumbnailsForTesting()

        XCTAssertEqual(aspect(url), 0.6, accuracy: 0.01)
        XCTAssertEqual(strip.cellStampForTesting(url: url), FileContentStamp.read(url))
    }

    /// The cell is back to a readable one: label, tooltip, no broken glyph.
    private func assertReadable(_ url: URL, line: UInt = #line) throws {
        let cell = try XCTUnwrap(strip.cellViewForTesting(url: url), line: line)
        XCTAssertEqual(aspect(url), 0.6, accuracy: 0.01, line: line)
        XCTAssertEqual(cell.accessibilityLabel(),
                       CellAccessibility.label(name: "1.jpg", rating: 0, flagged: false, isPair: false, failed: false), line: line)
        XCTAssertEqual(cell.toolTip, "1.jpg", line: line)
        XCTAssertEqual(cell.subviews.filter { $0 is NSImageView && !$0.isHidden }.count, 1, "no broken glyph", line: line)
    }

    /// The name was not there when the cell was made, so it has no stamp.
    func testACellMadeWhileTheNameWasMissingAsksAgain() async throws {
        let url = file(1)
        await show([FileImageSource(url: url)])

        try write(url, width: 24, date: 2_000_000)
        await strip.reloadChangedThumbnails(services: services)
        await strip.waitForThumbnailsForTesting()

        try assertReadable(url)
    }

    func testAHalfCopiedPhotoLosesTheCantPreviewMarkWhenItIsComplete() async throws {
        let url = file(1)
        try Data("half".utf8).write(to: url)
        await show([FileImageSource(url: url)])
        XCTAssertEqual(strip.cellViewForTesting(url: url)?.toolTip, "1.jpg \u{2014} can't preview")

        try write(url, width: 24, date: 2_000_000)
        await strip.reloadChangedThumbnails(services: services)
        await strip.waitForThumbnailsForTesting()

        try assertReadable(url)
    }

    /// A report while the first request has not read its stamp may ask twice:
    /// the picture still arrives, and the stamp settles.
    func testAReportDuringTheFirstRequestDoesNoHarm() async throws {
        let url = file(1)
        try write(url, width: 24, date: 2_000_000)
        let before = await services.thumbnailCache.statistics()
        strip.updateNeighbors([(idx: 0, source: FileImageSource(url: url))], current: 0, services: services)
        await strip.reloadChangedThumbnails(services: services)
        await strip.waitForThumbnailsForTesting()
        await strip.reloadChangedThumbnails(services: services)
        await strip.waitForThumbnailsForTesting()
        let after = await services.thumbnailCache.statistics()
        let lookups = { (s: ThumbStats) in s.memoryHits + s.diskHits + s.misses }
        XCTAssertLessThanOrEqual(lookups(after) - lookups(before), 2, "asked twice at most, and not again")

        try assertReadable(url)
        XCTAssertEqual(strip.cellStampForTesting(url: url), FileContentStamp.read(url))
    }

    /// Six files move one name up, last first: every name from 2 to 6 is another
    /// photo's now. The strip gets the URLs it had for those names.
    func testRenumberedFilesShowTheirOwnPictures() async throws {
        let widths = [24, 32, 40, 48, 56, 64]
        for (i, width) in widths.enumerated() { try write(file(i + 1), width: width, date: 1_000_000 + Double(i)) }
        let urls = (1...7).map { file($0) }
        await show(urls.prefix(6).map { FileImageSource(url: $0) })

        for number in stride(from: 6, through: 1, by: -1) {
            try FileManager.default.moveItem(at: file(number), to: file(number + 1))
        }
        await show(urls.suffix(6).map { FileImageSource(url: $0) })
        await strip.reloadChangedThumbnails(services: services)
        await strip.waitForThumbnailsForTesting()

        for (url, width) in zip(urls.suffix(6), widths) {
            XCTAssertEqual(aspect(url), CGFloat(width) / 40, accuracy: 0.01, url.lastPathComponent)
            XCTAssertEqual(strip.cellStampForTesting(url: url), FileContentStamp.read(url), url.lastPathComponent)
        }
    }
}

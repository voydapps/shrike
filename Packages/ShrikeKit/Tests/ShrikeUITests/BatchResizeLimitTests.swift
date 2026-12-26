//
//  BatchResizeLimitTests.swift
//  ShrikeUITests
//
//  Batch Resize has the limits of the Resize panel: a photo that would get
//  too large is told before the run, not after minutes of work.
//

import XCTest
import AppKit
import UniformTypeIdentifiers
@testable import ShrikeUI
@testable import ShrikeCore
@testable import ShrikeEdit
@testable import ShrikeIO

@MainActor
final class BatchResizeLimitTests: XCTestCase {

    private var dir: URL!

    override func setUp() async throws {
        dir = TestScratch.directory.appendingPathComponent("batch-limit-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDown() async throws { try? FileManager.default.removeItem(at: dir) }

    private func photo(_ name: String, _ width: Int, _ height: Int) throws -> ImageGroup {
        let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        let url = dir.appendingPathComponent(name)
        let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(dest, ctx.makeImage()!, nil)
        XCTAssertTrue(CGImageDestinationFinalize(dest))
        return ImageGroup(primary: url)
    }

    private func evaluate(_ groups: [ImageGroup], _ resize: ResizeOptions) async -> BatchModel.Evaluation {
        let plan = BatchPlan(items: groups, convert: nil, resize: resize, rotate: nil, rename: nil, output: .folder(dir), onConflict: .keepBoth)
        // A preview of one row: every photo of the queue counts all the same.
        return await BatchModel.evaluate(plan, runner: BatchRunner(fileOps: FileOps(metadata: nil, backups: nil, watchers: nil), backups: BackupStore(root: dir.appendingPathComponent("Backups"))), limit: 1)
    }

    func testPhotosThatWouldGetTooLargeStopTheRun() async throws {
        let groups = [try photo("small.jpg", 300, 200), try photo("wide.jpg", 900, 100), try photo("square.jpg", 600, 600)]
        let fine = await evaluate(groups, ResizeOptions(mode: .longEdge, value: 2048, dontEnlarge: false))
        XCTAssertNil(fine.tooLargeLine)
        let side = await evaluate(groups, ResizeOptions(mode: .percent, value: 3400, dontEnlarge: false))
        // wide: 30600 px; square: 20400 x 20400 = 416 megapixels; small: 10200 x 6800.
        XCTAssertEqual(side.tooLargeLine, "2 photos would get too large. The limit is 30000 px a side and 400 megapixels.")
        let one = await evaluate(groups, ResizeOptions(mode: .width, value: 30_001, dontEnlarge: false))
        XCTAssertEqual(one.tooLargeLine, "3 photos would get too large. The limit is 30000 px a side and 400 megapixels.")
        let kept = await evaluate(groups, ResizeOptions(mode: .longEdge, value: 40_000, dontEnlarge: true))
        XCTAssertNil(kept.tooLargeLine, "Don't enlarge keeps every photo's own size")
        let single = await evaluate([groups[1]], ResizeOptions(mode: .longEdge, value: 40_000, dontEnlarge: false))
        XCTAssertEqual(single.tooLargeLine, "“wide.jpg” would get too large. The limit is 30000 px a side and 400 megapixels.")
    }

    /// The run turns first and resizes then, so the limit counts for the turned photo.
    func testTheLimitCountsAfterTheTurn() async throws {
        let photo = try photo("t.jpg", 600, 400)
        func line(_ resize: ResizeOptions, rotate: Int) async -> String? {
            let plan = BatchPlan(items: [photo], convert: nil, resize: resize, rotate: rotate, rename: nil, output: .folder(dir), onConflict: .keepBoth)
            return await BatchModel.evaluate(plan, runner: BatchRunner(fileOps: FileOps(metadata: nil, backups: nil, watchers: nil),
                                                                       backups: BackupStore(root: dir.appendingPathComponent("Backups"))), limit: 1).tooLargeLine
        }
        let wide = ResizeOptions(mode: .width, value: 24_000, dontEnlarge: false)
        for (rotate, isTooLarge) in [(0, false), (1, true), (2, false), (-1, true), (3, true)] {   // 24000 x 16000 or 24000 x 36000
            let text = await line(wide, rotate: rotate)
            XCTAssertEqual(text != nil, isTooLarge, "\(rotate)")
        }
        let high = await line(ResizeOptions(mode: .height, value: 24_000, dontEnlarge: false), rotate: 1)   // 16000 x 24000
        XCTAssertNil(high)
    }

    /// The line is not only shown: the run does not start, and does once the size is right.
    func testTheRunWaitsForASizeThatFits() async throws {
        let runner = BatchRunner(fileOps: FileOps(metadata: nil, backups: nil, watchers: nil), backups: BackupStore(root: dir.appendingPathComponent("Backups")))
        let defaults = makeTestDefaults()
        let model = BatchModel(runner: runner, presetStore: BatchPresetStore(fileURL: dir.appendingPathComponent("presets.json")), defaults: defaults)
        model.add([try photo("a.jpg", 300, 200)])
        model.form.outputFolder = dir
        model.form.dontEnlarge = false
        model.form.resizeValue = 30_001
        await model.waitForPreview()
        XCTAssertTrue(model.isPreviewCurrent)
        XCTAssertEqual(model.validationMessage, "“a.jpg” would get too large. The limit is 30000 px a side and 400 megapixels.")
        XCTAssertFalse(model.canRun)
        model.run()
        XCTAssertEqual(model.phase, BatchModel.Phase.form, "nothing started")
        model.form.resizeValue = 1000
        await model.waitForPreview()
        XCTAssertNil(model.validationMessage)
        XCTAssertTrue(model.canRun)
    }

    func testOneRuleForBoth() {
        XCTAssertEqual(ResizeLimit.maximumSide, 30_000)
        XCTAssertTrue(ResizeLimit.isExceeded(CGSize(width: 25_000, height: 25_000), source: CGSize(width: 5000, height: 5000)))
        XCTAssertFalse(ResizeLimit.isExceeded(CGSize(width: 35_000, height: 900), source: CGSize(width: 40_000, height: 1000)), "smaller than it was")
    }
}

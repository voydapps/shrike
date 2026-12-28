//
//  BatchWindowTests.swift
//  ShrikeUITests
//
//  The Batch window on temp copies: the entry
//  points (Browser selection / whole folder, viewer list, F2 with several
//  items), the live preview (debounce, 200 rows, clashes), validation,
//  presets, the close alert with Keep Running (Dock badge, bounce) and
//  the VoiceOver strings. Windows are built offscreen and never shown.
//

import SwiftUI
import XCTest
import AppKit
import ImageIO
import UniformTypeIdentifiers
@testable import ShrikeUI
@testable import ShrikeCore
@testable import ShrikeIO
@testable import ShrikeEdit

@MainActor
final class BatchWindowTests: XCTestCase {

    private var dir: URL!
    private var backups: BackupStore!

    override func setUp() async throws {
        ShrikeDefaults.store.removeObject(forKey: BatchModel.lastFormKey)
        dir = TestScratch.directory
            .appendingPathComponent("shrike-batch-ui-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        backups = BackupStore(root: dir.appendingPathComponent("_backups", isDirectory: true), retentionDays: { 30 })
        BatchWindowController.presentsWindows = false
    }

    override func tearDown() async throws {
        ShrikeDefaults.store.removeObject(forKey: BatchModel.lastFormKey)
        if let current = BatchWindowController.current {
            await current.model.waitForRun()
            current.close()
        }
        BatchWindowController.presentsWindows = true
        await BatchUndo.lastTask?.value
        try? FileManager.default.removeItem(at: dir)
    }

    // MARK: Fixtures

    @discardableResult
    private func jpeg(_ name: String, in sub: String = "src", w: Int = 240, h: Int = 160,
                      type: UTType = .jpeg, dateTaken: String? = nil) throws -> URL {
        let folder = dir.appendingPathComponent(sub, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appendingPathComponent(name)
        let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpace(name: CGColorSpace.sRGB)!,
                            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        ctx.setFillColor(CGColor(srgbRed: 0.8, green: 0.3, blue: 0.1, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: w / 2, height: h))
        let dest = CGImageDestinationCreateWithURL(url as CFURL, type.identifier as CFString, 1, nil)!
        var props: [CFString: Any] = [:]
        if let dateTaken {
            props[kCGImagePropertyExifDictionary] = [kCGImagePropertyExifDateTimeOriginal: dateTaken]
        }
        CGImageDestinationAddImage(dest, ctx.makeImage()!, props as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(dest))
        return url
    }

    /// A 1 × 1 lossless WebP (ImageIO reads WebP but can't write it).
    private func webp(_ name: String, in sub: String = "src") throws -> URL {
        let bytes: [UInt8] = [0x52, 0x49, 0x46, 0x46, 0x1a, 0x00, 0x00, 0x00, 0x57, 0x45, 0x42, 0x50,
                              0x56, 0x50, 0x38, 0x4c, 0x0d, 0x00, 0x00, 0x00, 0x2f, 0x00, 0x00, 0x00,
                              0x10, 0x07, 0x10, 0x11, 0x11, 0x88, 0x88, 0xfe, 0x07, 0x00]
        let url = dir.appendingPathComponent(sub, isDirectory: true).appendingPathComponent(name)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(bytes).write(to: url)
        return url
    }

    private func groups(_ urls: [URL]) -> [ImageGroup] { urls.map { ImageGroup(primary: $0) } }

    private func makeModel() -> BatchModel {
        let runner = BatchRunner(fileOps: FileOps(metadata: nil, backups: backups, watchers: nil),
                                 backups: backups)
        return BatchModel(runner: runner,
                          presetStore: BatchPresetStore(fileURL: dir.appendingPathComponent("presets.plist")))
    }

    private func waitUntil(_ timeout: TimeInterval = TestWait.limit, _ condition: () -> Bool) async -> Bool {
        let end = Date().addingTimeInterval(timeout)
        while Date() < end {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return condition()
    }

    private func pixelSize(_ url: URL) -> CGSize? {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
              let w = props[kCGImagePropertyPixelWidth] as? Int,
              let h = props[kCGImagePropertyPixelHeight] as? Int else { return nil }
        return CGSize(width: w, height: h)
    }

    private func orientation(_ url: URL) -> Int? {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any] else { return nil }
        return props[kCGImagePropertyOrientation] as? Int ?? 1
    }

    private func names(in sub: String) -> [String] {
        let folder = dir.appendingPathComponent(sub, isDirectory: true)
        return ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).sorted()
    }

    private func runAndWait(_ model: BatchModel) async throws {
        let ready = await waitUntil { model.canRun }
        XCTAssertTrue(ready, "Run stays disabled: \(model.validationLine ?? "no line")")
        model.run()
        XCTAssertEqual(model.phase, .running)
        await model.waitForRun()
        XCTAssertEqual(model.phase, .done)
    }

    /// The "can't be read" line counts the whole queue, not only the preview's first 200 rows.
    func testUnreadableLineCountsPastThePreviewLimit() async throws {
        let good = try jpeg("good.jpg", in: "many")
        let folder = good.deletingLastPathComponent()
        var urls = [good]
        for i in 1..<(BatchModel.previewLimit + 5) {
            let url = folder.appendingPathComponent(String(format: "p%03d.jpg", i))
            try FileManager.default.copyItem(at: good, to: url)
            urls.append(url)
        }
        // Three unreadable files after row 200.
        for i in 0..<3 {
            let url = folder.appendingPathComponent("zz-broken\(i).jpg")
            try Data().write(to: url)
            urls.append(url)
        }
        let model = makeModel()
        var form = BatchForm(); form.convertOn = false; form.resizeOn = false
        form.rotateOn = true; form.outputFolder = nil
        model.form = form
        model.add(groups(urls))
        await model.waitForPreview()
        XCTAssertGreaterThan(model.queue.count, BatchModel.previewLimit)
        XCTAssertEqual(model.unreadableCount, 3)
        XCTAssertEqual(model.unreadableLine, "3 photos can't be read and will be skipped.")
    }

    /// The Run button, the summary and the "Change N original photos?" question count only
    /// the photos the run can process; the unreadable one is named in its own line.
    func testCountsLeaveOutUnreadablePhotos() async throws {
        let urls = try [jpeg("c1.jpg", in: "cnt"), jpeg("c2.jpg", in: "cnt")]
        let bad = urls[0].deletingLastPathComponent().appendingPathComponent("c3-bad.jpg")
        try Data([0xFF, 0xD8, 0xFF, 0xE0, 1, 2, 3]).write(to: bad)
        let model = makeModel()
        // L-4 (spec 28 §4): only a pixel job skips an unreadable photo; a
        // rename-only job renames it too, so this job also rotates.
        var form = BatchForm(); form.convertOn = false; form.resizeOn = false
        form.rotateOn = true
        form.renameOn = true; form.template = "pic-{counter}"; form.outputFolder = nil
        model.form = form
        model.add(groups(urls + [bad]))
        await model.waitForPreview()
        XCTAssertEqual(model.queue.count, 3)
        XCTAssertEqual(model.unreadableCount, 1)
        XCTAssertEqual(model.processableCount, 2)
        XCTAssertEqual(model.unreadableLine, "1 photo can't be read and will be skipped.")
        XCTAssertTrue(model.consequenceSummary.contains("2 original files"), model.consequenceSummary)
        XCTAssertEqual(BatchModel.Copy.runButton(model.processableCount), "Run 2 Photos")
        let plan = try XCTUnwrap(model.makePlan().plan)
        XCTAssertEqual(model.originalsAtRisk(plan).count, 2)
    }

    func testReviewRemainingPreservesNoncontiguousNamesWhileRunAnotherStartsFresh() async throws {
        let urls = try [jpeg("GPS.jpg"), jpeg("Coast.jpg"), jpeg("Gardener.jpg")]
        let sourceBytes = try urls.map { try Data(contentsOf: $0) }
        let model = makeModel(), output = dir.appendingPathComponent("out")
        var form = BatchForm(); form.format = .png; form.resizeOn = false
        form.renameOn = true; form.template = "{counter:000}_{name}"; form.counterStart = 7
        form.outputFolder = output; model.form = form; model.add(groups(urls))
        try await runAndWait(model)
        XCTAssertEqual(model.result?.doneCount, 3)
        let originalNames = ["007_GPS.png", "008_Coast.png", "009_Gardener.png"]
        let originalBytes = try originalNames.map { try Data(contentsOf: output.appendingPathComponent($0)) }

        model.runAnother(); XCTAssertTrue(model.queue.isEmpty)
        model.form.onConflict = .skip; model.add(groups(urls))
        try await runAndWait(model)
        XCTAssertEqual(model.result?.skippedCount, 3)
        model.selectedResultRows = Set([urls[0], urls[2]])
        model.reviewRemaining(); await model.waitForPreview()
        XCTAssertTrue(model.reviewingRemaining)
        XCTAssertEqual(model.queue.map(\.id), [urls[0], urls[2]])
        XCTAssertEqual(model.previewRows.map(\.outputName), ["007_GPS.png", "009_Gardener.png"])
        // A second Skip/Review must preserve the same job identity too.
        try await runAndWait(model)
        XCTAssertEqual(model.result?.skippedCount, 2)
        model.selectedResultRows = Set([urls[0], urls[2]])
        model.reviewRemaining(); model.form.onConflict = .keepBoth
        await model.waitForPreview()
        let preview = model.previewRows
        XCTAssertEqual(preview.map(\.outputName), ["007_GPS 2.png", "009_Gardener 2.png"])
        try await runAndWait(model)
        XCTAssertEqual(model.result?.doneCount, 2)
        XCTAssertEqual(Set(model.doneURLs), Set(preview.map(\.destination)))
        for i in urls.indices {
            XCTAssertEqual(try Data(contentsOf: urls[i]), sourceBytes[i])
            XCTAssertEqual(try Data(contentsOf: output.appendingPathComponent(originalNames[i])), originalBytes[i])
        }

        model.runAnother(); XCTAssertFalse(model.reviewingRemaining); XCTAssertTrue(model.queue.isEmpty)
        model.add([ImageGroup(primary: urls[2])]); await model.waitForPreview()
        XCTAssertEqual(model.previewRows.map(\.outputName), ["007_Gardener.png"],
                       "Run Another is a fresh batch, not protected retry provenance")
    }

    // MARK: 40 JPEGs → PNG, long edge 1000, into a folder

    func testVector1ConvertsFortyJPEGsToPNGAndKeepsOriginals() async throws {
        let sources = try (0..<40).map { try jpeg(String(format: "DSC_%04d.jpg", $0), w: 1200, h: 900) }
        let before = try sources.map { try Data(contentsOf: $0) }
        let model = makeModel()
        model.add(groups(sources))
        model.form.format = .png
        model.form.resizeMode = .longEdge
        model.form.resizeValue = 1000
        XCTAssertEqual(model.outputFolder?.lastPathComponent, "Shrike Export", "default <source>/Shrike Export")
        XCTAssertNil(model.inPlaceText)
        // Spec 28 §20.9: the sentence points at the path line below it.
        XCTAssertEqual(model.consequenceSummary, "Create 40 new photos in the folder below. Originals stay unchanged.")
        XCTAssertEqual(model.outputPathLine, model.outputFolder.map(UserFacingPath.string))

        try await runAndWait(model)
        let out = dir.appendingPathComponent("src/Shrike Export", isDirectory: true)
        let made = names(in: "src/Shrike Export")
        XCTAssertEqual(made.count, 40)
        XCTAssertTrue(made.allSatisfy { $0.hasSuffix(".png") })
        XCTAssertEqual(pixelSize(out.appendingPathComponent("DSC_0000.png")), CGSize(width: 1000, height: 750))
        for (i, url) in sources.enumerated() {
            XCTAssertEqual(try Data(contentsOf: url), before[i], "original \(i) untouched")
        }
        XCTAssertEqual(model.summary, "40 completed")
        XCTAssertTrue(model.skippedRows.isEmpty)
        XCTAssertNil(model.undoActionName, "new files: no undo")
        XCTAssertEqual(model.doneFolders, [out])
    }

    // MARK: Stop at 10 leaves no partial files

    func testVector2StopAtTenLeavesNoPartialFiles() async throws {
        let sources = try (0..<40).map { try jpeg(String(format: "IMG_%04d.jpg", $0), w: 2400, h: 1800) }
        let model = makeModel()
        model.add(groups(sources))
        model.form.format = .png
        model.form.resizeValue = 2000
        model.onProgress = { [weak model] done, _ in if done >= 10 { model?.stop() } }
        try await runAndWait(model)

        let result = try XCTUnwrap(model.result)
        XCTAssertLessThan(result.doneCount, 40, "the Stop took effect")
        XCTAssertGreaterThanOrEqual(result.doneCount, 10)
        let made = names(in: "src/Shrike Export")
        XCTAssertEqual(made.count, result.doneCount, "only finished files: \(made)")
        let out = dir.appendingPathComponent("src/Shrike Export", isDirectory: true)
        for name in made {
            XCTAssertFalse(name.hasPrefix("."), "no temp file \(name)")
            XCTAssertEqual(pixelSize(out.appendingPathComponent(name)), CGSize(width: 2000, height: 1500),
                           "\(name) is whole")
        }
        XCTAssertTrue(model.skippedRows.contains { $0.reason == "Canceled." })
        XCTAssertTrue(model.summary.hasPrefix("\(result.doneCount) completed · "))
    }

    // MARK: Bar and counter read the same numbers

    func testProgressBarFractionMatchesTheCounterEveryStep() async throws {
        let sources = try (0..<6).map { try jpeg(String(format: "IMG_%04d.jpg", $0), w: 800, h: 600) }
        let model = makeModel()
        model.add(groups(sources))
        model.form.format = .png
        var steps: [(Double, String)] = []
        model.onProgress = { [weak model] done, total in
            guard let model else { return }
            XCTAssertEqual(model.progressFraction, Double(done) / Double(total), accuracy: 1e-9)
            steps.append((model.progressFraction, model.progressLine))
        }
        try await runAndWait(model)
        XCTAssertFalse(steps.isEmpty)
        for (fraction, line) in steps {
            let parts = line.split(separator: " ").compactMap { Double($0) }
            XCTAssertEqual(fraction, parts[0] / parts[1], accuracy: 1e-9, "bar \(fraction) vs counter \(line)")
        }
        XCTAssertEqual(model.progressFraction, 1, accuracy: 1e-9)
    }

    /// The bar keeps its place when "about N s left" appears or changes.
    func testProgressBarStaysPutWhenTheTimeTextAppears() throws {
        let model = makeModel()
        let host = NSHostingView(rootView: BatchRunningView(model: model))
        host.frame = NSRect(x: 0, y: 0, width: 900, height: 300)
        let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.close() }
        /// Left edge (px) of the leftmost drawn pixel: the title, bar and
        /// file name share one left edge, so it moves if the block moves.
        func leftEdge() throws -> Int {
            host.layoutSubtreeIfNeeded()
            RunLoop.current.run(until: Date().addingTimeInterval(0.15))
            host.layoutSubtreeIfNeeded()
            let rep = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: rep)
            func level(_ x: Int, _ y: Int) -> CGFloat {
                guard let c = rep.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB) else { return 0 }
                return c.redComponent + c.greenComponent + c.blueComponent + c.alphaComponent
            }
            let bg = level(2, 2)
            for x in 0..<rep.pixelsWide {
                for y in stride(from: 0, to: rep.pixelsHigh * 7 / 10, by: 2) where abs(level(x, y) - bg) > 0.1 { return x }
            }
            return -1
        }
        let plain = try leftEdge()
        XCTAssertGreaterThan(plain, 0)
        model.setEtaTextForTesting("about 47 s left")
        XCTAssertEqual(try leftEdge(), plain)
        model.setEtaTextForTesting("about 3 min left")
        XCTAssertEqual(try leftEdge(), plain)
    }

    /// Two photos, one whose filled name is not usable: the Output box and the
    /// confirm sheet count the same one photo ("name", singular).
    func testInPlaceRenameTextCountsLikeTheConfirmSheet() async throws {
        let urls = try [jpeg("B.jpg"), jpeg(".lead.jpg")]   // ".leadx" would be hidden
        let model = makeModel()
        model.add(groups(urls))
        model.form.convertOn = false
        model.form.resizeOn = false
        model.form.renameOn = true
        model.form.template = "{name}x"
        let previewed = await waitUntil { model.isPreviewCurrent && model.invalidNameCount == 1 }
        XCTAssertTrue(previewed)
        let plan = try XCTUnwrap(model.makePlan().plan)
        XCTAssertEqual(model.originalsAtRisk(plan).count, 1)
        XCTAssertEqual(model.inPlaceText, BatchModel.ConfirmCopy.information(1, renameOnly: true))
        XCTAssertEqual(model.inPlaceText, "Only the name changes. Undo Batch can put the old name back.")
    }

    // MARK: {yyyy-MM-dd}_{lens}_{counter:00} with no lens data

    func testVector3MissingLensCollapsesSeparators() async throws {
        let src = try jpeg("DSC_0001.jpg", dateTaken: "2026:09:25 10:00:00")
        let model = makeModel()
        model.add(groups([src]))
        XCTAssertTrue(model.consequenceSummary.hasPrefix("Create 1 new photo in "))
        XCTAssertTrue(model.consequenceSummary.hasSuffix("Original stays unchanged."))
        model.form.convertOn = false
        model.form.resizeOn = false
        model.form.renameOn = true
        model.form.template = "{yyyy-MM-dd}_{lens}_{counter:00}"
        XCTAssertTrue(model.consequenceSummary.hasPrefix("Rename 1 original file."))
        XCTAssertTrue(model.renamesOnlyInPlace)
        // One photo: the singular words, as the confirm sheet says them.
        XCTAssertEqual(BatchModel.Copy.outputForm(inPlaceText: model.inPlaceText, writesToFolder: model.form.writesToFolder),
                       .notice("Only the name changes. Undo Batch can put the old name back."))
        XCTAssertEqual(model.inPlaceText, BatchModel.ConfirmCopy.information(1, renameOnly: true))
        model.form.rotateOn = true
        XCTAssertFalse(model.renamesOnlyInPlace, "rotate changes pixels")
        XCTAssertEqual(BatchModel.Copy.outputForm(inPlaceText: model.inPlaceText, writesToFolder: model.form.writesToFolder),
                       .notice("Changes the original files. Undo works while Shrike still has the backup."))
        model.form.rotateOn = false
        let previewed = await waitUntil { model.isPreviewCurrent }
        XCTAssertTrue(previewed)
        XCTAssertEqual(model.previewRows.first?.outputName, "2026-09-25_01.jpg")

        try await runAndWait(model)
        XCTAssertEqual(names(in: "src"), ["2026-09-25_01.jpg"])
        XCTAssertEqual(model.summary, "1 completed")
        XCTAssertEqual(model.undoActionName, "Batch Rename")
    }

    // MARK: Rotate only: 3 JPEGs rewritten, the WebP skipped

    func testVector4RotateOnlySkipsWebPWithReason() async throws {
        let jpegs = try (1...3).map { try jpeg("R\($0).jpg") }
        let webpFile = try webp("R4.webp")
        let webpBefore = try Data(contentsOf: webpFile)
        let model = makeModel()
        model.add(groups(jpegs + [webpFile]))
        model.form.convertOn = false
        model.form.resizeOn = false
        model.form.rotateOn = true
        model.form.rotation = .right
        XCTAssertEqual(model.inPlaceText, "Changes the original files. Undo works while Shrike still has the backup.")
        XCTAssertTrue(model.consequenceSummary.hasPrefix("Rotate 4 original files."))
        let previewed = await waitUntil { model.isPreviewCurrent }
        XCTAssertTrue(previewed)
        XCTAssertEqual(model.previewRows.last?.skip, .cannotRotateLosslessly, "the preview says so first")

        try await runAndWait(model)
        for url in jpegs { XCTAssertEqual(orientation(url), 6, "\(url.lastPathComponent): EXIF rewrite") }
        XCTAssertEqual(try Data(contentsOf: webpFile), webpBefore)
        XCTAssertEqual(model.skippedRows, [BatchModel.SkippedRow(
            name: "R4.webp", reason: "This file type can't be rotated without re-encoding — skipped.", source: webpFile,
            isIntentionalSkip: true)])
        XCTAssertEqual(model.summary, "3 completed · 1 skipped")
        XCTAssertEqual(model.undoActionName, "Batch Rotate")
    }

    // MARK: ⌘Z after a batch rename (F2 with several items)

    func testVector5UndoAfterBatchRenameRestoresAllNames() async throws {
        let originals = ["A.jpg", "B.jpg", "C.jpg"]
        for name in originals { try jpeg(name, in: "trip") }
        let folder = dir.appendingPathComponent("trip", isDirectory: true)
        var services = ShrikeServices.makeDefault()
        services.backupStore = nil
        let browser = BrowserWindowController(services: services, initialFolder: folder)
        defer { browser.close() }
        let content = browser.contentController
        let listed = await waitUntil { content.visibleItems.count == 3 }
        XCTAssertTrue(listed)
        XCTAssertTrue(content.select(urls: content.visibleItems.map(\.url)))

        browser.renameSelection()   // F2 with several items
        let batch = try XCTUnwrap(BatchWindowController.current)
        let model = batch.model
        XCTAssertEqual(model.queue.count, 3)
        XCTAssertTrue(model.form.renameOn, "opens with Rename on")
        XCTAssertFalse(model.form.writesToFolder, "rename in place")
        XCTAssertEqual(model.presetTitle, "Rename by date")
        model.form.template = "Trip_{counter:000}"

        try await runAndWait(model)
        XCTAssertEqual(names(in: "trip"), ["Trip_001.jpg", "Trip_002.jpg", "Trip_003.jpg"])
        let undo = try XCTUnwrap(browser.window?.undoManager)
        XCTAssertEqual(undo.undoActionName, "Batch Rename")

        undo.undo()
        await BatchUndo.lastTask?.value
        XCTAssertEqual(names(in: "trip"), originals)
    }

    /// Done screen, Actions > Undo Batch: Edit > Undo must stop offering the same
    /// batch (audit on-screen L6) and leave the window's other undos alone.
    func testUndoBatchFromTheDoneScreenDropsOnlyItsOwnUndo() async throws {
        let originals = ["A.jpg", "B.jpg"]
        for name in originals { try jpeg(name, in: "trip2") }
        let folder = dir.appendingPathComponent("trip2", isDirectory: true)
        var services = ShrikeServices.makeDefault()
        services.backupStore = nil
        let browser = BrowserWindowController(services: services, initialFolder: folder)
        defer { browser.close() }
        let content = browser.contentController
        let listed = await waitUntil { content.visibleItems.count == 2 }
        XCTAssertTrue(listed)
        let undo = try XCTUnwrap(browser.window?.undoManager)
        final class Other { var ran = false }
        let other = Other()
        undo.registerUndo(withTarget: other) { $0.ran = true }
        undo.setActionName("Other Change")

        XCTAssertTrue(content.select(urls: content.visibleItems.map(\.url)))
        browser.renameSelection()
        let batch = try XCTUnwrap(BatchWindowController.current)
        batch.model.form.template = "Trip_{counter:000}"
        try await runAndWait(batch.model)
        XCTAssertEqual(undo.undoActionName, "Batch Rename")
        XCTAssertTrue(batch.canUndoBatch)

        batch.undoBatch()
        await BatchUndo.lastTask?.value
        XCTAssertEqual(names(in: "trip2"), originals)
        XCTAssertFalse(batch.canUndoBatch)
        // The Done screen says the batch was taken back and offers nothing that is gone.
        XCTAssertTrue(batch.model.isUndone)
        XCTAssertEqual(batch.model.resultTitle, "Batch undone")
        XCTAssertEqual(batch.model.summary, "The changes were taken back.")
        XCTAssertNil(batch.model.undoActionName)
        XCTAssertTrue(batch.model.doneURLs.isEmpty)
        XCTAssertEqual(undo.undoActionName, "Other Change", "the batch's own undo is gone, the other stays")
        undo.undo()
        XCTAssertTrue(other.ran)
    }

    /// Edit > Undo with the Batch window key: enabled with the batch's title,
    /// runs the same Undo Batch once, then is disabled.
    func testEditUndoInTheBatchWindowRunsUndoBatchOnce() async throws {
        let originals = ["A.jpg", "B.jpg"]
        for name in originals { try jpeg(name, in: "trip3") }
        let folder = dir.appendingPathComponent("trip3", isDirectory: true)
        var services = ShrikeServices.makeDefault()
        services.backupStore = nil
        let browser = BrowserWindowController(services: services, initialFolder: folder)
        defer { browser.close() }
        let content = browser.contentController
        let listed = await waitUntil { content.visibleItems.count == 2 }
        XCTAssertTrue(listed)
        XCTAssertTrue(content.select(urls: content.visibleItems.map(\.url)))
        browser.renameSelection()
        let batch = try XCTUnwrap(BatchWindowController.current)
        let window = try XCTUnwrap(batch.window as? BatchWindow)
        let item = NSMenuItem(title: "Undo", action: NSSelectorFromString("undo:"), keyEquivalent: "z")
        XCTAssertFalse(window.validateMenuItem(item), "no batch has run yet")
        batch.model.form.template = "Trip_{counter:000}"
        try await runAndWait(batch.model)
        XCTAssertTrue(window.validateMenuItem(item))
        XCTAssertEqual(item.title, "Undo Batch Rename")

        window.undo(item)
        await BatchUndo.lastTask?.value
        XCTAssertEqual(names(in: "trip3"), originals)
        XCTAssertTrue(batch.model.isUndone)
        XCTAssertFalse(window.validateMenuItem(item), "used once: disabled afterwards")
        XCTAssertEqual(item.title, "Undo")
        XCTAssertNotEqual(browser.window?.undoManager?.undoActionName, "Batch Rename",
                          "the browser's Edit > Undo no longer offers it")
        window.undo(item)   // a second ⌘Z does nothing
        await BatchUndo.lastTask?.value
        XCTAssertEqual(names(in: "trip3"), originals)
        XCTAssertTrue(batch.model.isUndone)
    }

    /// Review Remaining after an undoable in-place rename: the form is up, so
    /// ⌘Z is the window's normal undo (the fields' typing), never Undo Batch.
    func testEditUndoInTheReviewFormIsTextUndoNotUndoBatch() async throws {
        for name in ["A.jpg", "B.jpg", "Trip_001.jpg"] { try jpeg(name, in: "trip4") }
        let folder = dir.appendingPathComponent("trip4", isDirectory: true)
        var services = ShrikeServices.makeDefault()
        services.backupStore = nil
        let browser = BrowserWindowController(services: services, initialFolder: folder)
        defer { browser.close() }
        let content = browser.contentController
        let listed = await waitUntil { content.visibleItems.count == 3 }
        XCTAssertTrue(listed)
        XCTAssertTrue(content.select(urls: content.visibleItems.map(\.url).filter { $0.lastPathComponent != "Trip_001.jpg" }))
        browser.renameSelection()
        let batch = try XCTUnwrap(BatchWindowController.current)
        let window = try XCTUnwrap(batch.window as? BatchWindow)
        batch.model.form.template = "Trip_{counter:000}"
        batch.model.form.onConflict = .skip
        try await runAndWait(batch.model)
        XCTAssertEqual(batch.model.result?.skippedCount, 1)
        let item = NSMenuItem(title: "Undo", action: NSSelectorFromString("undo:"), keyEquivalent: "z")
        XCTAssertTrue(window.validateMenuItem(item), "the Done screen offers Undo Batch")
        XCTAssertEqual(item.title, "Undo Batch Rename")
        let after = names(in: "trip4")
        batch.model.reviewRemaining(includingIntentionalSkips: true); await batch.model.waitForPreview()
        XCTAssertTrue(batch.model.reviewingRemaining)
        XCTAssertNotNil(batch.model.result, "the result is still there behind the form")
        // Typing in a form field registers on the window's undo manager.
        final class Typed { var undone = false }
        let typed = Typed()
        let undo = try XCTUnwrap(window.undoManager)
        undo.registerUndo(withTarget: typed) { $0.undone = true }
        XCTAssertTrue(window.validateMenuItem(item))
        XCTAssertFalse(item.title.contains("Batch"), item.title)
        window.undo(item)
        await BatchUndo.lastTask?.value
        XCTAssertTrue(typed.undone, "⌘Z undoes the typing")
        XCTAssertEqual(names(in: "trip4"), after, "no Undo Batch from the form")
        XCTAssertFalse(batch.model.isUndone)
    }

    // MARK: Entry points

    func testBrowserBatchTakesSelectionOrWholeFolder() async throws {
        for name in ["a.jpg", "b.jpg", "c.jpg"] { try jpeg(name, in: "folder") }
        let browser = BrowserWindowController(services: ShrikeServices.makeDefault(),
                                              initialFolder: dir.appendingPathComponent("folder"))
        defer { browser.close() }
        let content = browser.contentController
        let listed = await waitUntil { content.visibleItems.count == 3 }
        XCTAssertTrue(listed)
        content.deselectAll()
        XCTAssertTrue(browser.canPerform(.batch))

        browser.perform(.batch)
        let first = try XCTUnwrap(BatchWindowController.current)
        XCTAssertEqual(first.model.queue.map(\.name), ["a.jpg", "b.jpg", "c.jpg"], "nothing selected: the folder")
        XCTAssertEqual(first.model.scopeDescription, "All shown in “folder”")
        XCTAssertEqual(first.window?.title, "Batch")
        XCTAssertEqual(first.window?.subtitle, "3 photos")
        XCTAssertFalse(first.model.form.renameOn)
        first.close()
        XCTAssertNil(BatchWindowController.current)

        let chosen = content.visibleItems.suffix(2).map(\.url)
        XCTAssertTrue(content.select(urls: chosen))
        browser.perform(.batch)
        XCTAssertEqual(BatchWindowController.current?.model.queue.map(\.id), chosen, "the selection")
        XCTAssertEqual(BatchWindowController.current?.model.scopeDescription, "Selected in “folder”")

        let menuTitles = content.tableViewForTesting.menu?.items.map(\.title) ?? []
        XCTAssertTrue(menuTitles.contains("Batch…"), "context menu: \(menuTitles)")
        let item = try XCTUnwrap(content.tableViewForTesting.menu?.items.first { $0.title == "Batch…" })
        XCTAssertEqual(item.action, ShrikeMainMenu.commandAction)
        XCTAssertEqual(item.shrikeCommand, .batch)
    }

    func testViewerBatchTakesTheListAndASecondOpenAddsItems() async throws {
        let a = try jpeg("a.jpg"), b = try jpeg("b.jpg"), c = try jpeg("c.jpg")
        var services = ShrikeServices.makeDefault()
        services.backupStore = nil
        let viewer = ViewerWindow(groups: groups([a, b]), startIndex: 0, services: services)
        defer { viewer.close() }
        viewer.markDisplayedForTesting(0)
        XCTAssertTrue(viewer.canPerform(.batch))
        XCTAssertEqual(ViewerKeyMap.action(for: .batch, context: .viewer), .batch)

        viewer.perform(.batch)
        let batch = try XCTUnwrap(BatchWindowController.current)
        // L-3 (spec 28 §3): Batch from the viewer takes the shown photo only.
        XCTAssertEqual(batch.model.queue.map(\.id), [a])

        // A second ⌥⌘B adds to the open window (no duplicates).
        BatchWindowController.open(groups: groups([b, c]), services: services, launcher: viewer)
        XCTAssertTrue(BatchWindowController.current === batch, "one window")
        XCTAssertEqual(batch.model.queue.map(\.id), [a, b, c])
        XCTAssertEqual(batch.window?.title, "Batch")
        XCTAssertEqual(batch.window?.subtitle, "3 photos")

        let window = try XCTUnwrap(batch.window)
        XCTAssertEqual(window.contentMinSize, NSSize(width: 760, height: 520))
        XCTAssertEqual(window.contentRect(forFrameRect: window.frame).size, NSSize(width: 880, height: 600))
        XCTAssertNil(window.toolbar, "no toolbar")
    }

    // MARK: Preview, validation, tokens

    func testPreviewDebouncesAndShowsTwoHundredRowsThenAndMore() async throws {
        let sources = try (0..<205).map { try jpeg(String(format: "P%03d.jpg", $0), w: 16, h: 12) }
        let model = makeModel()
        model.add(groups(sources))
        XCTAssertFalse(model.isPreviewCurrent, "waits 150 ms")
        XCTAssertEqual(BatchModel.previewDebounce, .milliseconds(150))
        let previewed = await waitUntil { model.isPreviewCurrent }
        XCTAssertTrue(previewed)
        XCTAssertEqual(model.previewRows.count, 200)
        XCTAssertEqual(model.moreCount, 5)
        XCTAssertEqual(BatchModel.Copy.andMore(model.moreCount), "and 5 more")
        XCTAssertEqual(model.previewRows.first?.outputName, "P000.jpg")

        // Drag to reorder: the moved item comes first.
        model.move(from: IndexSet(integer: 3), to: 0)
        XCTAssertEqual(model.queue.first?.name, "P003.jpg")
        model.selection = [model.queue[0].id, model.queue[1].id]
        model.removeSelected()
        XCTAssertEqual(model.queue.count, 203)
        XCTAssertEqual(model.title, "Batch")
        XCTAssertEqual(model.subtitle, "203 photos")
    }

    func testClashRowIsMarkedAndKeepBothRenames() async throws {
        let src = try jpeg("a.jpg")
        try jpeg("a.png", in: "src/Shrike Export")
        let model = makeModel()
        model.add(groups([src]))
        model.form.format = .png
        let previewed = await waitUntil { model.isPreviewCurrent }
        XCTAssertTrue(previewed)
        let row = try XCTUnwrap(model.previewRows.first)
        XCTAssertTrue(row.nameClash)
        XCTAssertEqual(row.outputName, "a 2.png", "Keep Both")

        model.form.onConflict = .skip
        _ = await waitUntil { model.isPreviewCurrent }
        XCTAssertEqual(model.previewRows.first?.skip, .nameExists)
    }

    func testValidationLinesDisableRun() async throws {
        let model = makeModel()
        XCTAssertEqual(model.validationLine, "Add photos to the queue.")
        XCTAssertFalse(model.canRun)

        model.add(groups([try jpeg("a.jpg")]))
        _ = await waitUntil { model.isPreviewCurrent }
        XCTAssertTrue(model.canRun)
        XCTAssertNil(model.validationLine)

        model.form.convertOn = false
        model.form.resizeOn = false
        _ = await waitUntil { model.isPreviewCurrent }
        XCTAssertEqual(model.validationLine, "Choose at least one operation.")
        XCTAssertFalse(model.canRun)

        model.form.renameOn = true
        model.form.template = "{foo}_{counter}"
        XCTAssertEqual(model.templateError, "Unknown name part {foo}. Choose one from Insert Field…")
        XCTAssertEqual(model.validationLine, "Unknown name part {foo}. Choose one from Insert Field…")
        XCTAssertFalse(model.canRun)

        model.form.template = "{name"
        XCTAssertEqual(model.templateError, "Missing “}” in the name.")

        model.form.template = "{name}_x"
        _ = await waitUntil { model.isPreviewCurrent }
        XCTAssertNil(model.templateError)
        XCTAssertTrue(model.canRun)

        // Convert on with an output folder that can't exist.
        model.form.convertOn = true
        model.form.outputFolder = URL(fileURLWithPath: "/nonexistent-shrike-\(UUID().uuidString)/out")
        _ = await waitUntil { model.isPreviewCurrent }
        XCTAssertEqual(model.validationLine, "Choose an output folder.")
        XCTAssertFalse(model.canRun)
    }

    func testNonpositiveResizeValueRemainsVisibleAndDisablesRun() async throws {
        let model = makeModel()
        model.add(groups([try jpeg("a.jpg")]))
        model.form.resizeOn = true
        model.form.resizeValue = 0
        _ = await waitUntil { model.isPreviewCurrent }

        XCTAssertEqual(model.makePlan().plan?.resize?.value, 0, "plan must preserve the entered value")
        XCTAssertEqual(model.validationLine, "Resize size must be greater than zero.")
        XCTAssertFalse(model.canRun)
    }

    func testTokensPopoverListsEveryToken() {
        let listed = BatchTokens.groups.flatMap(\.tokens)
        XCTAssertEqual(Set(listed), Set(RenameTemplate.tokens))
        XCTAssertEqual(listed.count, RenameTemplate.tokens.count, "no token twice")
        // Every chip parses.
        for token in listed { XCTAssertNoThrow(try RenameTemplate(parsing: token)) }
    }

    func testResizeModeSwitchResetsNumber() {
        let model = makeModel()
        model.setResizeMode(.percent)
        XCTAssertEqual(model.form.resizeValue, 50)
        model.setResizeMode(.width)
        XCTAssertEqual(model.form.resizeValue, 2048)
        model.form.resizeValue = 800
        model.setResizeMode(.height)
        XCTAssertEqual(model.form.resizeValue, 800, "pixels to pixels keeps the number")
    }

    // MARK: Presets

    func testPresetsMatchApplySaveAndDelete() async throws {
        let model = makeModel()
        await model.reloadPresets()
        XCTAssertEqual(model.presets.map(\.name), ["Web 2048", "Email 1280", "Rename by date"])
        XCTAssertEqual(model.presetTitle, "Web 2048", "the default form")
        XCTAssertNil(model.deletablePresetName, "built-ins can't be deleted")
        // The Preset menu checks exactly the current preset.
        XCTAssertEqual(model.presets.filter(model.isCurrent).map(\.name), ["Web 2048"])

        model.apply(try XCTUnwrap(model.presets.first { $0.name == "Email 1280" }))
        XCTAssertEqual(model.form.quality, 80)
        XCTAssertEqual(model.form.resizeValue, 1280)
        XCTAssertEqual(model.presetTitle, "Email 1280")

        model.form.quality = 70
        XCTAssertEqual(model.presetTitle, "Custom")
        XCTAssertEqual(model.presets.filter(model.isCurrent).map(\.name), [], "Custom checks nothing")
        try await model.savePreset(named: "Mine")
        XCTAssertEqual(model.presets.last?.name, "Mine")
        XCTAssertEqual(model.presetTitle, "Mine")
        XCTAssertEqual(model.deletablePresetName, "Mine")
        XCTAssertEqual(model.presets.filter(model.isCurrent).map(\.name), ["Mine"])

        do {
            try await model.savePreset(named: "Web 2048")
            XCTFail("built-in names are taken")
        } catch {
            XCTAssertEqual(error as? BatchPresetError, .builtInName("Web 2048"))
        }

        try await model.deletePreset(named: "Mine")
        XCTAssertFalse(model.presets.contains { $0.name == "Mine" })
        XCTAssertEqual(model.presetTitle, "Custom")

        model.apply(try XCTUnwrap(model.presets.first { $0.name == "Rename by date" }))
        XCTAssertFalse(model.form.convertOn)
        XCTAssertFalse(model.form.resizeOn)
        XCTAssertTrue(model.form.renameOn)
        XCTAssertEqual(model.form.template, "{yyyy-MM-dd}_{counter:000}")
    }

    func testSavePresetThroughTheWindow() async throws {
        let batch = BatchWindowController.open(groups: groups([try jpeg("a.jpg")]),
                                               services: ShrikeServices.makeDefault(), launcher: nil)
        batch.presetNameResponder = { "Night JPEGs \(UUID().uuidString.prefix(6))" }
        batch.model.form.quality = 93
        batch.savePreset()
        let saved = await waitUntil { batch.model.presetTitle.hasPrefix("Night JPEGs") }
        XCTAssertTrue(saved)
        let name = batch.model.presetTitle

        // Delete asks first; Cancel keeps the preset.
        var asked: [String] = []
        batch.deletePresetResponder = { asked.append($0); return false }
        batch.deletePreset(name)
        await TestWait.until { !asked.isEmpty }
        try await Task.sleep(for: .milliseconds(100))   // on purpose: the preset must stay
        XCTAssertEqual(asked, ["Delete the preset “\(name)”?"])
        XCTAssertEqual(batch.model.presetTitle, name)
        XCTAssertTrue(batch.model.presets.contains { $0.name == name })

        batch.deletePresetResponder = { _ in true }
        batch.deletePreset(name)
        let deleted = await waitUntil { batch.model.presetTitle == "Custom" }
        XCTAssertTrue(deleted)
        XCTAssertFalse(batch.model.presets.contains { $0.name == name })
    }

    // MARK: Return runs the batch

    private func openThree(_ tag: String) async throws -> (BatchWindowController, NSWindow) {
        let sources = try (0..<3).map { try jpeg("\(tag)\($0).jpg") }
        let batch = BatchWindowController.open(groups: groups(sources),
                                               services: ShrikeServices.makeDefault(), launcher: nil)
        batch.model.form.format = .png
        let ready = await waitUntil { batch.model.canRun }
        XCTAssertTrue(ready)
        let window = try XCTUnwrap(batch.window)
        window.contentView?.layoutSubtreeIfNeeded()
        return (batch, window)
    }

    private func press(_ window: NSWindow, _ chars: String, _ code: UInt16, _ mods: NSEvent.ModifierFlags = []) -> Bool {
        let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: mods, timestamp: 0,
                                     windowNumber: window.windowNumber, context: nil, characters: chars,
                                     charactersIgnoringModifiers: chars, isARepeat: false, keyCode: code)!
        return window.performKeyEquivalent(with: event)
    }

    /// Return is the default-button key, and Command-Return still works.
    func testReturnAndCommandReturnPressRun() async throws {
        for (tag, mods) in [("A", NSEvent.ModifierFlags()), ("B", .command)] {
            let (batch, window) = try await openThree(tag)
            XCTAssertTrue(press(window, "\r", 36, mods))
            XCTAssertEqual(batch.model.phase, .running, "key with \(mods) presses Run")
            await batch.model.waitForRun()
            batch.close()
        }
    }

    private func textFields(in view: NSView) -> [NSTextField] {
        view.subviews.flatMap { ($0 as? NSTextField).map { [$0] } ?? [] } + view.subviews.flatMap { textFields(in: $0) }
    }

    /// The Done view draws "Review Remaining…" only when it has something to
    /// retry, so a fully successful run shows no greyed-out button.
    func testReviewRemainingIsOfferedOnlyWhenSomethingRemains() async throws {
        let urls = try (0..<2).map { try jpeg("OK\($0).jpg") }
        let model = makeModel()
        var form = BatchForm(); form.format = .png; form.resizeOn = false
        form.outputFolder = dir.appendingPathComponent("ok-out"); model.form = form; model.add(groups(urls))
        try await runAndWait(model)
        XCTAssertEqual(model.result?.doneCount, 2)
        XCTAssertFalse(model.canReviewRemaining, "everything succeeded: nothing to review, button hidden")
    }

    func testFieldKeysTellPlainReturnAndEscFromTheRest() {
        func key(_ code: UInt16, _ mods: NSEvent.ModifierFlags = [], _ type: NSEvent.EventType = .keyDown) -> NSEvent {
            NSEvent.keyEvent(with: type, location: .zero, modifierFlags: mods, timestamp: 0, windowNumber: 0,
                             context: nil, characters: "\r", charactersIgnoringModifiers: "\r",
                             isARepeat: false, keyCode: code)!
        }
        XCTAssertEqual(BatchFieldKeys.key(key(36)), .plainReturn)
        XCTAssertEqual(BatchFieldKeys.key(key(76)), .plainReturn, "keypad Enter")
        XCTAssertEqual(BatchFieldKeys.key(key(36, .command)), .other, "Command-Return always runs")
        XCTAssertEqual(BatchFieldKeys.key(key(36, [], .keyUp)), .other)
        XCTAssertEqual(BatchFieldKeys.key(key(53)), .plainEscape)
        XCTAssertEqual(BatchFieldKeys.key(key(53, .option)), .other)
        XCTAssertTrue(BatchFieldKeys.endedWithReturn(["NSTextMovement": NSTextMovement.return.rawValue]))
        XCTAssertFalse(BatchFieldKeys.endedWithReturn(["NSTextMovement": NSTextMovement.tab.rawValue]))
        XCTAssertFalse(BatchFieldKeys.endedWithReturn(nil))
    }

    /// End to end: Return with a field open only commits it; the next Return runs.
    func testReturnInAnOpenFieldCommitsThenSecondReturnRuns() async throws {
        let (batch, window) = try await openThree("E")
        defer { batch.close() }
        let field = try XCTUnwrap(textFields(in: window.contentView!).first { $0.isEditable })
        XCTAssertTrue(window.makeFirstResponder(field))
        XCTAssertNotNil(field.currentEditor())
        _ = press(window, "\r", 36)
        XCTAssertEqual(batch.model.phase, .form, "Return in a field does not start the batch")
        XCTAssertNil(field.currentEditor(), "the field was committed")
        _ = press(window, "\r", 36)
        XCTAssertEqual(batch.model.phase, .running, "the next Return runs")
        await batch.model.waitForRun()
    }

    func testReturnDoesNothingWhileRunIsDisabled() async throws {
        let (batch, window) = try await openThree("C")
        defer { batch.close() }
        batch.model.form.renameOn = true
        batch.model.form.template = "{nonsense}"
        let blocked = await waitUntil { !batch.model.canRun }
        XCTAssertTrue(blocked)
        window.contentView?.layoutSubtreeIfNeeded()
        _ = press(window, "\r", 36)
        _ = press(window, "\r", 36, .command)
        XCTAssertEqual(batch.model.phase, .form, "a disabled Run ignores Return")
    }

    // MARK: Close while running, Dock badge, VoiceOver

    func testKeepRunningHidesWindowBadgesDockAndBouncesAtTheEnd() async throws {
        let sources = try (0..<24).map { try jpeg(String(format: "K%02d.jpg", $0), w: 2000, h: 1500) }
        let batch = BatchWindowController.open(groups: groups(sources),
                                               services: ShrikeServices.makeDefault(), launcher: nil)
        var badges: [String?] = []
        var bounces = 0
        var announced: [String] = []
        var asked: (String, String)?
        batch.dockBadge = { badges.append($0) }
        batch.requestAttention = { bounces += 1 }
        batch.announce = { announced.append($0) }
        batch.closeAlertResponder = { message, info in
            asked = (message, info)
            return 1   // Keep Running
        }
        let model = batch.model
        model.form.format = .png
        let ready = await waitUntil { model.canRun }
        XCTAssertTrue(ready)
        model.run()
        let window = try XCTUnwrap(batch.window)

        XCTAssertFalse(batch.windowShouldClose(window), "running: ask first")
        let hidden = await waitUntil { batch.isHiddenWhileRunning }
        XCTAssertTrue(hidden)
        XCTAssertEqual(asked?.0, "Stop the batch?")
        XCTAssertEqual(asked?.1, "Completed changes are kept; no new photos are started.", "no frozen count")
        XCTAssertTrue(badges.last??.hasSuffix("%") ?? false, "Dock badge: \(badges)")

        await model.waitForRun()
        XCTAssertEqual(model.phase, .done)
        XCTAssertNil(badges.last ?? "x", "badge cleared at the end")
        XCTAssertEqual(bounces, 1, "the Dock icon bounces once")
        XCTAssertFalse(batch.isHiddenWhileRunning)
        XCTAssertEqual(announced, ["24 completed"], "VoiceOver hears the summary")
        XCTAssertTrue(batch.windowShouldClose(window), "done: closes without asking")
    }

    func testStopFromTheCloseAlertStopsAndCloses() async throws {
        let sources = try (0..<24).map { try jpeg(String(format: "S%02d.jpg", $0), w: 2000, h: 1500) }
        let batch = BatchWindowController.open(groups: groups(sources),
                                               services: ShrikeServices.makeDefault(), launcher: nil)
        batch.announce = { _ in }
        batch.closeAlertResponder = { _, _ in 0 }   // Stop
        let model = batch.model
        model.form.format = .png
        let ready = await waitUntil { model.canRun }
        XCTAssertTrue(ready)
        model.run()
        XCTAssertFalse(batch.windowShouldClose(try XCTUnwrap(batch.window)))
        await Task.yield()
        let stopping = await waitUntil { model.isStopping || model.phase == .done }
        XCTAssertTrue(stopping)
        await model.waitForRun()
        let closed = await waitUntil { BatchWindowController.current == nil }
        XCTAssertTrue(closed, "Stop closes the window once the batch has stopped")
        XCTAssertTrue(model.skippedRows.contains { $0.reason == "Canceled." } || model.result?.doneCount == 24)
    }

    // MARK: Pass 2n task 2: first window size (spec 28 §14)

    func testFittedHeightRule() {
        XCTAssertEqual(BatchWindowController.fittedHeight(content: 600, chrome: 60, visibleScreenHeight: 1000), 660)
        XCTAssertEqual(BatchWindowController.fittedHeight(content: 100, chrome: 60, visibleScreenHeight: 1000), 600, "floor")
        XCTAssertEqual(BatchWindowController.fittedHeight(content: 2000, chrome: 60, visibleScreenHeight: 1000), 760, "760 cap")
        XCTAssertEqual(BatchWindowController.fittedHeight(content: 2000, chrome: 60, visibleScreenHeight: 800), 720, "90 %")
        XCTAssertEqual(BatchWindowController.fittedHeight(content: 100, chrome: 60, visibleScreenHeight: 600), 540,
                       "the screen cap beats the 600 floor")
        XCTAssertEqual(BatchWindowController.fittedHeight(content: 2000, chrome: 60, visibleScreenHeight: 400), 520,
                       "a tiny screen never goes below the minimum")
    }

    /// The real form measures itself; after a hand resize it no longer moves the window.
    func testAfterAHandResizeTheFormDoesNotMoveTheWindow() async throws {
        let model = makeModel()
        let batch = BatchWindowController(model: model)
        defer { batch.close() }
        let window = try XCTUnwrap(batch.window)
        model.add(groups([try jpeg("hand1.jpg")]))
        await model.waitForPreview()
        for _ in 0..<3 { window.contentView?.layoutSubtreeIfNeeded(); await batch.fitTask?.value }
        batch.windowDidEndLiveResize(Notification(name: NSWindow.didEndLiveResizeNotification, object: window))
        window.setContentSize(NSSize(width: 880, height: 900))
        let top = window.frame.maxY
        model.form.renameOn = true; model.form.resizeOn = true; model.form.convertOn = true
        await model.waitForPreview()
        for _ in 0..<3 { window.contentView?.layoutSubtreeIfNeeded(); await batch.fitTask?.value }
        XCTAssertEqual(window.contentView?.bounds.height ?? 0, 900, accuracy: 0.5, "the user's size stays")
        XCTAssertEqual(window.frame.maxY, top)
    }

    func testRealFormFitsBetweenTheMinimumAndTheCap() async throws {
        let model = makeModel()
        let batch = BatchWindowController(model: model)
        defer { batch.close() }
        let window = try XCTUnwrap(batch.window)
        let visible = (window.screen ?? NSScreen.main)?.visibleFrame.height ?? 900
        model.add(groups([try jpeg("fit1.jpg"), try jpeg("fit2.jpg")]))
        await model.waitForPreview()
        for _ in 0..<3 { window.contentView?.layoutSubtreeIfNeeded(); await batch.fitTask?.value }
        let first = window.contentView?.bounds.height ?? 0
        model.form.renameOn = true; model.form.resizeOn = true; model.form.convertOn = true
        await model.waitForPreview()
        for _ in 0..<3 { window.contentView?.layoutSubtreeIfNeeded(); await batch.fitTask?.value }
        let all = window.contentView?.bounds.height ?? 0
        print("Batch content height: default \(first), all on \(all) (visible \(visible))")
        await batch.fitTask?.value
        XCTAssertGreaterThanOrEqual(first, 520)
        XCTAssertGreaterThanOrEqual(all, first, "the window grows with the form, never shrinks")
        XCTAssertLessThanOrEqual(all, max(min(760, visible * 0.9), 520) + 0.5)
    }

    private func firstFitHeight(photos: Int) async throws -> (batch: BatchWindowController, model: BatchModel, height: CGFloat) {
        let model = makeModel()
        let batch = BatchWindowController(model: model)
        let window = try XCTUnwrap(batch.window)
        let source = try jpeg("q0.jpg")
        var urls = [source]
        for i in 1..<photos {
            let url = source.deletingLastPathComponent().appendingPathComponent("q\(i).jpg")
            try FileManager.default.copyItem(at: source, to: url)
            urls.append(url)
        }
        model.add(groups(urls))
        await model.waitForPreview()
        for _ in 0..<3 { window.contentView?.layoutSubtreeIfNeeded(); await batch.fitTask?.value }
        return (batch, model, window.contentView?.bounds.height ?? 0)
    }

    /// Spec 28 §14 (pass 2o): the preview list scrolls in its own box and is not
    /// part of the fit, so a long queue opens the window at the same height.
    func testALongQueueOpensAtTheSameHeightAndLaterPhotosDoNotGrowIt() async throws {
        let two = try await firstFitHeight(photos: 2)
        two.batch.close()
        try? FileManager.default.removeItem(at: dir.appendingPathComponent("src"))
        let many = try await firstFitHeight(photos: 300)
        defer { many.batch.close() }
        XCTAssertEqual(many.height, two.height, accuracy: 0.5, "300 photos open as tall as 2")
        let window = try XCTUnwrap(many.batch.window)
        let visible = (window.screen ?? NSScreen.main)?.visibleFrame.height ?? 900
        XCTAssertGreaterThanOrEqual(two.height, min(600, visible * 0.9) - 0.5)

        let source = dir.appendingPathComponent("src/q0.jpg")
        var more: [URL] = []
        for i in 300..<330 {
            let url = dir.appendingPathComponent("src/q\(i).jpg")
            try FileManager.default.copyItem(at: source, to: url)
            more.append(url)
        }
        many.model.add(groups(more))
        await many.model.waitForPreview()
        for _ in 0..<3 { window.contentView?.layoutSubtreeIfNeeded(); await many.batch.fitTask?.value }
        XCTAssertEqual(window.contentView?.bounds.height ?? 0, many.height, accuracy: 0.5, "more photos change nothing")

        many.model.form.renameOn = true; many.model.form.resizeOn = true; many.model.form.convertOn = true
        await many.model.waitForPreview()
        for _ in 0..<3 { window.contentView?.layoutSubtreeIfNeeded(); await many.batch.fitTask?.value }
        let grown = window.contentView?.bounds.height ?? 0
        XCTAssertGreaterThanOrEqual(grown, many.height, "a longer form may grow the window")
        XCTAssertLessThanOrEqual(grown, max(min(760, visible * 0.9), 520) + 0.5, "never above the cap")
    }

    func testVoiceOverAndBadgeStrings() {
        XCTAssertEqual(BatchModel.Copy.progress(17, 42), "17 of 42")
        XCTAssertEqual(BatchModel.Copy.stopAlertInfo, "Completed changes are kept; no new photos are started.")
        XCTAssertEqual(BatchWindowController.badge(completed: 17, total: 42), "40%")
        XCTAssertEqual(BatchModel.Copy.windowTitle, "Batch")
        XCTAssertEqual(BatchModel.Copy.subtitle(42), "42 photos")
        XCTAssertEqual(BatchModel.Copy.subtitle(1), "1 photo")
        XCTAssertEqual(BatchModel.Copy.runButton(42), "Run 42 Photos")
        XCTAssertEqual(BatchModel.eta(completed: 10, total: 20, elapsed: .seconds(10)), "about 10 s left")
        XCTAssertEqual(BatchModel.eta(completed: 1, total: 20, elapsed: .seconds(10)), "about 4 min left")
        XCTAssertNil(BatchModel.eta(completed: 0, total: 20, elapsed: .seconds(10)))
    }

    func testDoneViewActionsUseTheResult() async throws {
        let src = try jpeg("a.jpg")
        let batch = BatchWindowController.open(groups: groups([src]),
                                               services: ShrikeServices.makeDefault(), launcher: nil)
        var revealed: [URL] = []
        var opened: [URL] = []
        batch.announce = { _ in }
        batch.revealInFinder = { revealed = $0 }
        batch.openInShrike = { opened = $0 }
        batch.pasteboard = NSPasteboard(name: NSPasteboard.Name("shrike.tests.batch.\(UUID().uuidString)"))
        defer { batch.pasteboard.releaseGlobally() }
        try await runAndWait(batch.model)

        let out = dir.appendingPathComponent("src/Shrike Export", isDirectory: true)
        // The calm Done view names the Output folder under the summary.
        XCTAssertTrue(batch.model.skippedRows.isEmpty)
        XCTAssertEqual(batch.model.resultFolder?.standardizedFileURL.path, out.standardizedFileURL.path)
        XCTAssertEqual(batch.model.resultFolderText, UserFacingPath.string(out))
        XCTAssertFalse(try XCTUnwrap(batch.model.resultFolderText).hasPrefix("/private/"))
        batch.showInFinder()
        XCTAssertEqual(revealed, [out.appendingPathComponent("a.jpg")])
        batch.openResultInShrike()
        XCTAssertEqual(opened, [out])
        var announcements: [(String, NSAccessibilityPriorityLevel)] = []
        batch.toastHost.announce = { text, priority in announcements.append((text, priority)) }
        batch.copyLog()
        let log = try XCTUnwrap(batch.pasteboard.string(forType: .string))
        XCTAssertTrue(log.hasPrefix("1 completed"), log)
        XCTAssertTrue(log.contains("a.jpg → "), log)
        XCTAssertEqual(batch.toastHost.content?.message, BatchWindowController.Copy.logCopied)
        XCTAssertEqual(batch.toastHost.content?.duration, 2.5, "copy confirmation is transient")
        XCTAssertEqual(announcements.count, 1)
        XCTAssertEqual(announcements.first?.0, BatchWindowController.Copy.logCopied)
        XCTAssertEqual(announcements.first?.1, .medium)
        let contentView = try XCTUnwrap(batch.window?.contentView)
        contentView.setFrameSize(BatchWindowController.contentSize)
        contentView.layoutSubtreeIfNeeded()
        batch.toastHost.layoutSubtreeIfNeeded()
        XCTAssertTrue(batch.toastHost.superview === contentView)
        XCTAssertEqual(contentView.subviews.count, 2)
        let hostedContent = try XCTUnwrap(contentView.subviews.first)
        XCTAssertFalse(hostedContent === batch.toastHost)
        XCTAssertEqual(hostedContent.frame, contentView.bounds,
                       "the SwiftUI content remains a full-size sibling")
        XCTAssertTrue(contentView.subviews[1] === batch.toastHost,
                      "the AppKit toast is the front-most sibling above SwiftUI")
        XCTAssertEqual(batch.toastHost.frame.height, ToastHostView.height)
        XCTAssertGreaterThan(batch.toastHost.frame.midY, contentView.bounds.midY,
                             "the toast stays above the centered Batch results")
        batch.toastHost.alphaValue = 1
        contentView.layoutSubtreeIfNeeded()
        XCTAssertEqual(batch.toastHost.look, .solid,
                       "showing the toast builds its visible AppKit surface")
        let toastCenter = batch.toastHost.convert(
            NSPoint(x: batch.toastHost.bounds.midX, y: batch.toastHost.bounds.midY), to: contentView)
        let hit = try XCTUnwrap(contentView.hitTest(toastCenter))
        XCTAssertTrue(hit === batch.toastHost || hit.isDescendant(of: batch.toastHost),
                      "the visible toast receives events above the hosted results")
        let bitmap = try XCTUnwrap(contentView.bitmapImageRepForCachingDisplay(in: contentView.bounds))
        contentView.cacheDisplay(in: contentView.bounds, to: bitmap)
        let emptyPillPoint = batch.toastHost.convert(
            NSPoint(x: batch.toastHost.bounds.maxX - 10, y: batch.toastHost.bounds.midY), to: contentView)
        let sampleX = Int(emptyPillPoint.x.rounded())
        let sampleY = Int(emptyPillPoint.y.rounded())
        let sampleColors = [sampleY, bitmap.pixelsHigh - sampleY].compactMap {
            bitmap.colorAt(x: sampleX, y: $0)?.usingColorSpace(.deviceRGB)
        }
        let sampleBrightnesses = sampleColors.map {
            0.2126 * $0.redComponent + 0.7152 * $0.greenComponent + 0.0722 * $0.blueComponent
        }
        XCTAssertTrue(sampleBrightnesses.contains(where: { $0 < 0.45 }),
                      "the rendered toast capsule is visibly dark over the Batch content")

        // A second ⌥⌘B after Done starts a fresh form with the new items.
        let b = try jpeg("b.jpg")
        BatchWindowController.open(groups: groups([b]), services: ShrikeServices.makeDefault(), launcher: nil)
        XCTAssertEqual(batch.model.phase, .form)
        XCTAssertEqual(batch.model.queue.map(\.id), [b])
    }
}

/// Offscreen pictures of the three views for a visual check. Runs only
/// when SHRIKE_BATCH_SNAPSHOT_DIR names a folder (never in a normal run).
@MainActor
final class BatchWindowSnapshotHarness: XCTestCase {

    func testRenderFormRunningAndDone() async throws {
        guard let out = ProcessInfo.processInfo.environment["SHRIKE_BATCH_SNAPSHOT_DIR"] else {
            throw XCTSkip("set SHRIKE_BATCH_SNAPSHOT_DIR to render")
        }
        let dir = TestScratch.directory
            .appendingPathComponent("shrike-batch-snap-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        var urls: [URL] = []
        for i in 0..<6 {
            let url = dir.appendingPathComponent(String(format: "DSC_%04d.jpg", i))
            let ctx = CGContext(data: nil, width: 600, height: 400, bitsPerComponent: 8, bytesPerRow: 0,
                                space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
            let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil)!
            CGImageDestinationAddImage(dest, ctx.makeImage()!, nil)
            CGImageDestinationFinalize(dest)
            urls.append(url)
        }
        BatchWindowController.presentsWindows = false
        defer { BatchWindowController.presentsWindows = true }
        let batch = BatchWindowController.open(groups: urls.map { ImageGroup(primary: $0) },
                                               services: ShrikeServices.makeDefault(), launcher: nil)
        defer { batch.close() }
        batch.announce = { _ in }
        let model = batch.model
        model.form.renameOn = true
        model.form.template = "{yyyy-MM-dd}_{foo}"
        try await Task.sleep(for: .milliseconds(400))
        try snapshot(batch, to: out, name: "batch-form-error")
        model.form.template = "{yyyy-MM-dd}_{counter:000}"
        try await Task.sleep(for: .milliseconds(600))
        batch.window?.appearance = NSAppearance(named: .aqua)
        try snapshot(batch, to: out, name: "batch-form")
        batch.window?.appearance = NSAppearance(named: .darkAqua)
        try snapshot(batch, to: out, name: "batch-form-dark")
        batch.window?.appearance = nil
        model.run()
        try snapshot(batch, to: out, name: "batch-running")
        await model.waitForRun()
        try await Task.sleep(for: .milliseconds(100))
        batch.window?.appearance = NSAppearance(named: .aqua)
        try snapshot(batch, to: out, name: "batch-done")
        batch.window?.appearance = NSAppearance(named: .darkAqua)
        try snapshot(batch, to: out, name: "batch-done-dark")

        // Rotate only, with a WebP that can't be rotated: the reason list.
        let webp = dir.appendingPathComponent("Z_0001.webp")
        try Data([0x52, 0x49, 0x46, 0x46, 0x1a, 0x00, 0x00, 0x00, 0x57, 0x45, 0x42, 0x50,
                  0x56, 0x50, 0x38, 0x4c, 0x0d, 0x00, 0x00, 0x00, 0x2f, 0x00, 0x00, 0x00,
                  0x10, 0x07, 0x10, 0x11, 0x11, 0x88, 0x88, 0xfe, 0x07, 0x00]).write(to: webp)
        let renamed = try FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "jpg" }.sorted { $0.path < $1.path }
        batch.close()
        let second = BatchWindowController.open(groups: (renamed.prefix(3) + [webp]).map { ImageGroup(primary: $0) },
                                                services: ShrikeServices.makeDefault(), launcher: nil)
        defer { second.close() }
        second.announce = { _ in }
        second.model.form.convertOn = false
        second.model.form.resizeOn = false
        second.model.form.renameOn = false
        second.model.form.rotateOn = true
        try await Task.sleep(for: .milliseconds(400))
        // Convert and Resize off: their labels and the Quality slider grey
        // out.
        second.window?.appearance = NSAppearance(named: .darkAqua)
        try snapshot(second, to: out, name: "batch-form-convert-off-dark")
        second.model.run()
        await second.model.waitForRun()
        try await Task.sleep(for: .milliseconds(100))
        second.window?.appearance = NSAppearance(named: .aqua)
        try snapshot(second, to: out, name: "batch-done-skipped")
        second.window?.appearance = NSAppearance(named: .darkAqua)
        try snapshot(second, to: out, name: "batch-done-skipped-dark")
    }

    private func snapshot(_ batch: BatchWindowController, to folder: String, name: String) throws {
        let window = try XCTUnwrap(batch.window)
        let view = try XCTUnwrap(window.contentView)
        view.layoutSubtreeIfNeeded()
        view.displayIfNeeded()
        CATransaction.flush()
        let scale = 2
        let size = view.bounds.size
        let ctx = try XCTUnwrap(CGContext(
            data: nil, width: Int(size.width) * scale, height: Int(size.height) * scale,
            bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        ctx.scaleBy(x: CGFloat(scale), y: CGFloat(scale))
        if view.isFlipped {
            ctx.translateBy(x: 0, y: size.height)
            ctx.scaleBy(x: 1, y: -1)
        }
        let isDark = window.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        ctx.setFillColor(isDark ? CGColor(gray: 0.16, alpha: 1) : CGColor(gray: 0.93, alpha: 1))
        ctx.fill(CGRect(origin: .zero, size: size))
        let layer = try XCTUnwrap(view.layer)
        layer.render(in: ctx)
        let rep = NSBitmapImageRep(cgImage: try XCTUnwrap(ctx.makeImage()))
        let data = try XCTUnwrap(rep.representation(using: .png, properties: [:]))
        try data.write(to: URL(fileURLWithPath: folder).appendingPathComponent("\(name).png"))
    }
}

@MainActor
final class BatchWorkingNameTests: XCTestCase {
    func testNameIsTheFirstUnfinishedPhotoInPlanOrder() {
        let a = ImageGroup(primary: URL(fileURLWithPath: "/x/a.jpg"))
        let b = ImageGroup(primary: URL(fileURLWithPath: "/x/b.jpg"))
        let c = ImageGroup(primary: URL(fileURLWithPath: "/x/c.jpg"))
        XCTAssertEqual(BatchModel.workingName(queue: [a, b, c], finished: [], fallback: "z"), "a.jpg")
        // Workers finish out of order: b first, then a. "2 of 3" must show c, not a.
        XCTAssertEqual(BatchModel.workingName(queue: [a, b, c], finished: [b], fallback: "b.jpg"), "a.jpg")
        XCTAssertEqual(BatchModel.workingName(queue: [a, b, c], finished: [b, a], fallback: "a.jpg"), "c.jpg")
        XCTAssertEqual(BatchModel.workingName(queue: [a, b, c], finished: [a, b, c], fallback: "c.jpg"), "c.jpg")
    }
}

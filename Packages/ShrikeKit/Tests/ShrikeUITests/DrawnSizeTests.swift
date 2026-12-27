//
//  DrawnSizeTests.swift
//  ShrikeUITests
//
//  Spec 25 §1: every place that shows a size shows the size of the image
//  as drawn right now (rotate, undo, external change).
//

import XCTest
import AppKit
import ImageIO
import UniformTypeIdentifiers
@testable import ShrikeUI
@testable import ShrikeCore
@testable import ShrikeEdit
@testable import ShrikeIO

private func waitForSignal(_ semaphore: DispatchSemaphore) -> Bool {
    semaphore.wait(timeout: .now() + 3) == .success
}

@MainActor
final class DrawnSizeTests: XCTestCase {

    private var root: URL!
    private var dir: URL!
    private var store: BackupStore!

    override func setUp() async throws {
        root = TestScratch.directory
            .appendingPathComponent("shrike-drawn-\(UUID().uuidString)", isDirectory: true)
        dir = root.appendingPathComponent("Photos", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        store = BackupStore(root: root.appendingPathComponent("Backups", isDirectory: true))
        ViewerWindow.orientationWriteDelay = .milliseconds(500)
    }

    override func tearDown() async throws {
        ViewerWindow.orientationWriteDelay = .milliseconds(500)
        try? FileManager.default.removeItem(at: root)
    }

    /// A viewer on `url` once its own first paint has landed. It used to
    /// be handed a stand-in image with no source ID instead; the viewer's
    /// real paint then still came later, and its new source ID cleared
    /// the drawn size. Here that paint landed after the header read; on
    /// the slower runner it sometimes landed after the rotate, and the
    /// size stayed nil because the same item is not titled again.
    private func viewer(_ url: URL) async -> ViewerWindow {
        var services = ShrikeServices.makeDefault()
        services.backupStore = store
        let viewer = ViewerWindow(groups: [ImageGroup(primary: url)], startIndex: 0, services: services)
        let deadline = Date().addingTimeInterval(10)
        while viewer.imageViewForTesting.sourceID == nil || viewer.displayedItem == nil, Date() < deadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertNotNil(viewer.imageViewForTesting.sourceID, "The viewer painted its own photo")
        XCTAssertNotNil(viewer.displayedItem)
        return viewer
    }

    private func settle(_ viewer: ViewerWindow, containing text: String) async -> Bool {
        let deadline = Date().addingTimeInterval(3)
        while Date() < deadline {
            if viewer.subtitle.contains(text) { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return viewer.subtitle.contains(text)
    }

    // Vector 1: the swap is immediate, survives the write, and a reopened viewer agrees.
    func testRotateSwapsTheDrawnSizeAtOnceAndKeepsItAfterTheWrite() async throws {
        let url = dir.appendingPathComponent("a.jpg")
        try SaveFlowTests.writeImage(url, type: .jpeg)   // 16 x 8
        let viewer = await viewer(url)
        defer { viewer.close() }
        viewer.updateTitle()
        let landscape = await settle(viewer, containing: "16 × 8")
        XCTAssertTrue(landscape, viewer.subtitle)

        viewer.dispatch(.rotateRight)
        XCTAssertTrue(viewer.subtitle.contains("8 × 16"), viewer.subtitle)
        XCTAssertEqual(viewer.imageViewForTesting.sourcePixelSize, CGSize(width: 8, height: 16))
        await viewer.waitForOrientationWrites()
        let kept = await settle(viewer, containing: "8 × 16")
        XCTAssertTrue(kept, viewer.subtitle)
        let deadline = Date().addingTimeInterval(3)
        while viewer.imageViewForTesting.sourcePixelSize != CGSize(width: 8, height: 16), Date() < deadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(viewer.imageViewForTesting.sourcePixelSize, CGSize(width: 8, height: 16))

        let again = await self.viewer(url)
        defer { again.close() }
        again.updateTitle()
        let portrait = await settle(again, containing: "8 × 16")
        XCTAssertTrue(portrait, again.subtitle)
    }

    /// A delayed filesystem notification can arrive after Shrike's own
    /// orientation write has completed. The redraw must keep the known
    /// rotated dimensions attached to the replacement pixels while the
    /// asynchronous header-size read is in flight.
    func testDelayedWatcherRedrawAfterRotateKeepsKnownDrawnSize() async throws {
        let watching = ViewerWindow.watchFoldersForTesting
        ViewerWindow.watchFoldersForTesting = false
        defer { ViewerWindow.watchFoldersForTesting = watching }
        let url = dir.appendingPathComponent("delayed-watcher.jpg")
        try SaveFlowTests.writeImage(url, type: .jpeg)
        let viewer = await viewer(url)
        defer { viewer.close() }
        viewer.updateTitle()
        let landscape = await settle(viewer, containing: "16 × 8")
        XCTAssertTrue(landscape, viewer.subtitle)

        viewer.dispatch(.rotateRight)
        await viewer.waitForOrientationWrites()
        XCTAssertEqual(viewer.imageViewForTesting.sourcePixelSize, CGSize(width: 8, height: 16))

        let metadataReadStarted = DispatchSemaphore(value: 0)
        let allowMetadataRead = DispatchSemaphore(value: 0)
        defer { allowMetadataRead.signal() }
        viewer.headerPixelSizeReaderForTesting = { url in
            metadataReadStarted.signal()
            allowMetadataRead.wait()
            return WindowTitles.headerPixelSize(of: url)
        }
        // Model a decoded source replacement: setImage clears the size
        // when its source identity changes, while the old dimensions are
        // still the only known value until metadata finishes loading.
        let displayed = try XCTUnwrap(viewer.imageViewForTesting.image)
        viewer.imageViewForTesting.setImage(displayed, sourceID: nil)
        viewer.imageViewForTesting.sourcePixelSize = CGSize(width: 8, height: 16)
        let redrawsBeforeWatcher = viewer.redrawCount
        // Exercise a late FolderWatcher modification after the orientation
        // write completes. The read is explicitly gated so the assertion
        // checks the size during refresh, not after metadata happens to land.
        viewer.didChangeFileOnDisk(url, fit: false)
        let deadline = Date().addingTimeInterval(3)
        while viewer.redrawCount == redrawsBeforeWatcher, Date() < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(viewer.redrawCount, redrawsBeforeWatcher + 1)
        let metadataReadHasStarted = await Task.detached {
            waitForSignal(metadataReadStarted)
        }.value
        XCTAssertTrue(metadataReadHasStarted, "metadata read should be waiting at the test gate")
        XCTAssertEqual(viewer.imageViewForTesting.sourcePixelSize, CGSize(width: 8, height: 16))
        allowMetadataRead.signal()
        viewer.headerPixelSizeReaderForTesting = nil
        let portrait = await settle(viewer, containing: "8 × 16")
        XCTAssertTrue(portrait, viewer.subtitle)
        XCTAssertEqual(viewer.imageViewForTesting.sourcePixelSize, CGSize(width: 8, height: 16))
    }

    /// A window closed while its redraw decodes must not draw that redraw.
    func testViewerClosedDuringARedrawDecodeDoesNotDrawIt() async throws {
        let watching = ViewerWindow.watchFoldersForTesting
        ViewerWindow.watchFoldersForTesting = false
        defer { ViewerWindow.watchFoldersForTesting = watching }
        let url = dir.appendingPathComponent("closed-during-redraw.jpg")
        try SaveFlowTests.writeImage(url, type: .jpeg)
        let viewer = await viewer(url)
        let drawnBefore = viewer.redrawCount
        viewer.redrawAfterDecodeForTesting = { viewer.close() }
        await viewer.redrawDisplayedKeepingViewNow()
        viewer.redrawAfterDecodeForTesting = nil
        XCTAssertEqual(viewer.redrawCount, drawnBefore, "a redraw whose window closed meanwhile draws nothing")
        XCTAssertNil(viewer.imageViewForTesting.image)
    }

    /// A modified-file event that arrives after the window is closed draws and decodes
    /// nothing, and the window is still freed. (Without the guard at the top of the redraw
    /// nothing observable differs here: the decode queue refuses after close; the test
    /// above is the one that can fail.)
    func testLateWatcherEventOnAClosedViewerDrawsNothingAndTheWindowIsFreed() throws {
        try runWithoutXCTestEventPump { try await self.lateWatcherEventOnAClosedViewerDrawsNothingAndTheWindowIsFreed() }
    }
    private func lateWatcherEventOnAClosedViewerDrawsNothingAndTheWindowIsFreed() async throws {
        let watching = ViewerWindow.watchFoldersForTesting
        ViewerWindow.watchFoldersForTesting = false
        defer { ViewerWindow.watchFoldersForTesting = watching }
        let url = dir.appendingPathComponent("late-watcher.jpg")
        try SaveFlowTests.writeImage(url, type: .jpeg)
        weak var weakViewer: ViewerWindow?
        var passedDecode = false
        var redrawsAtClose: UInt64 = 0
        do {
            let viewer = await viewer(url)
            weakViewer = viewer
            viewer.redrawAfterDecodeForTesting = { passedDecode = true }
            viewer.close()
            await viewer.waitForResourceTeardownForTesting()
            redrawsAtClose = viewer.redrawCount
            // The real entry: the redraw task starts after the close.
            viewer.didChangeFileOnDisk(url, fit: false)
            await viewer.redrawDisplayedKeepingViewNow()
            XCTAssertEqual(viewer.redrawCount, redrawsAtClose, "a closed viewer must not draw")
            XCTAssertNil(viewer.imageViewForTesting.image, "a closed viewer must not show a photo again")
        }
        let freed = await Self.settle(timeout: 10) { weakViewer == nil }
        // Report-only on the GitHub runner (see ClosedViewerReport), strict on the Mac.
        if !freed { ClosedViewerReport.raise(["the closed window was not freed within 10 s"]) }
        XCTAssertFalse(passedDecode, "a closed viewer must not decode and draw")
    }

    /// Waits up to `timeout` for `condition`; a bounded look, not a fixed sleep.
    private static func settle(timeout: TimeInterval, _ condition: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return condition()
    }

    /// The flake of `testDelayedWatcherRedrawAfterRotateKeepsKnownDrawnSize`, made
    /// certain: a size read that saw the file before a turn landed after the
    /// turn was written, and put the old (landscape) size back.
    func testStaleSizeReadLandingAfterRotateIsDropped() async throws {
        let url = dir.appendingPathComponent("stale-read.jpg")
        try SaveFlowTests.writeImage(url, type: .jpeg)
        let viewer = await viewer(url)
        defer { viewer.close() }
        viewer.updateTitle()
        let landscape = await settle(viewer, containing: "16 × 8")
        XCTAssertTrue(landscape, viewer.subtitle)
        // Read A: reads the unturned file, then waits at the gate.
        let readStarted = DispatchSemaphore(value: 0), allowRead = DispatchSemaphore(value: 0)
        defer { allowRead.signal() }
        viewer.headerPixelSizeReaderForTesting = { url in
            let size = WindowTitles.headerPixelSize(of: url)
            readStarted.signal()
            allowRead.wait()
            return size
        }
        viewer.headerPixelSizes[url] = nil
        viewer.updateTitle()
        let started = await Task.detached { waitForSignal(readStarted) }.value
        XCTAssertTrue(started)
        // Read B lands first, as the viewer's own read did in the flake.
        viewer.headerPixelSizeReaderForTesting = nil
        viewer.updateTitle()
        let known = await settle(viewer, containing: "16 × 8")
        XCTAssertTrue(known, viewer.subtitle)
        viewer.dispatch(.rotateRight)
        await viewer.waitForOrientationWrites()
        XCTAssertEqual(viewer.imageViewForTesting.sourcePixelSize, CGSize(width: 8, height: 16))
        allowRead.signal()
        // A bounded negative wait: with the bug read A lands within a few ms.
        let deadline = Date().addingTimeInterval(1)
        while viewer.imageViewForTesting.sourcePixelSize == CGSize(width: 8, height: 16), Date() < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(viewer.imageViewForTesting.sourcePixelSize, CGSize(width: 8, height: 16))
        XCTAssertTrue(viewer.subtitle.contains("8 × 16"), viewer.subtitle)
    }

    /// Turned while the size is unknown; the read lands after the write timer
    /// cleared the pending turn (file not yet written when it read): the title
    /// still ends with the turned size.
    func testTurnWhileSizeUnknownWithReadLandingAfterTheWriteEndsTurned() async throws {
        let url = dir.appendingPathComponent("unknown-turn.jpg")
        try SaveFlowTests.writeImage(url, type: .jpeg)
        let viewer = await viewer(url)
        defer { viewer.close() }
        viewer.updateTitle()
        let landscape = await settle(viewer, containing: "16 × 8")
        XCTAssertTrue(landscape, viewer.subtitle)
        // The read gets the unturned file, then waits at the gate.
        let readStarted = DispatchSemaphore(value: 0), allowRead = DispatchSemaphore(value: 0)
        defer { allowRead.signal() }
        viewer.headerPixelSizeReaderForTesting = { url in
            let size = WindowTitles.headerPixelSize(of: url)
            readStarted.signal()
            allowRead.wait()
            return size
        }
        viewer.headerPixelSizes[url] = nil
        viewer.updateTitle()
        let started = await Task.detached { waitForSignal(readStarted) }.value
        XCTAssertTrue(started)
        viewer.headerPixelSizeReaderForTesting = nil
        viewer.dispatch(.rotateRight)              // size unknown: nothing to swap yet
        await viewer.waitForOrientationWrites()    // pending cleared, file written
        allowRead.signal()                         // the old read lands now
        let turned = await settle(viewer, containing: "8 × 16")
        XCTAssertTrue(turned, viewer.subtitle)
        let deadline = Date().addingTimeInterval(1)
        while !viewer.subtitle.contains("16 × 8"), Date() < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(viewer.subtitle.contains("8 × 16"), viewer.subtitle)
    }

    // Vector 1b: a turn pressed before the size read returned still ends portrait.
    func testRotateBeforeTheFirstReadReturnedStillEndsPortrait() async throws {
        let url = dir.appendingPathComponent("early.jpg")
        try SaveFlowTests.writeImage(url, type: .jpeg)
        let viewer = await viewer(url)
        defer { viewer.close() }
        viewer.updateTitle()
        viewer.dispatch(.rotateRight)     // nothing cached yet
        let portrait = await settle(viewer, containing: "8 × 16")
        XCTAssertTrue(portrait, viewer.subtitle)
        XCTAssertEqual(viewer.headerPixelSizes[url], CGSize(width: 8, height: 16))
    }

    // Vector 2: net zero within the quiet period returns to the original, no write.
    func testRotateThenBackIsTheOriginalSize() async throws {
        let url = dir.appendingPathComponent("b.jpg")
        let before = try SaveFlowTests.writeImage(url, type: .jpeg)
        let viewer = await viewer(url)
        defer { viewer.close() }
        viewer.updateTitle()
        _ = await settle(viewer, containing: "16 × 8")
        viewer.dispatch(.rotateRight)
        viewer.dispatch(.rotateLeft)
        XCTAssertTrue(viewer.subtitle.contains("16 × 8"), viewer.subtitle)
        await viewer.waitForOrientationWrites()
        XCTAssertEqual(try Data(contentsOf: url), before)
    }

    // Vector 4: undo returns to the original size after it lands.
    func testUndoReturnsTheOriginalSize() async throws {
        let url = dir.appendingPathComponent("c.jpg")
        try SaveFlowTests.writeImage(url, type: .jpeg)
        let viewer = await viewer(url)
        defer { viewer.close() }
        viewer.updateTitle()
        _ = await settle(viewer, containing: "16 × 8")
        viewer.dispatch(.rotateRight)
        await viewer.waitForOrientationWrites()
        viewer.undoManagerForTesting.undo()
        await viewer.waitForFileVersionSwap()
        let back = await settle(viewer, containing: "16 × 8")
        XCTAssertTrue(back, viewer.subtitle)
    }

    // Vector 6: the file is overwritten from outside.
    func testExternalChangeReadsTheNewSize() async throws {
        let url = dir.appendingPathComponent("d.jpg")
        try SaveFlowTests.writeImage(url, type: .jpeg)
        let viewer = await viewer(url)
        defer { viewer.close() }
        viewer.updateTitle()
        _ = await settle(viewer, containing: "16 × 8")

        let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(dest, SaveFlowTests.image(width: 100, height: 50), nil)
        XCTAssertTrue(CGImageDestinationFinalize(dest))
        viewer.didChangeFileOnDisk(url, fit: false)
        XCTAssertNil(viewer.headerPixelSizes[url], "the cached size is dropped")
        viewer.updateTitle()
        let changed = await settle(viewer, containing: "100 × 50")
        XCTAssertTrue(changed, viewer.subtitle)
    }
}

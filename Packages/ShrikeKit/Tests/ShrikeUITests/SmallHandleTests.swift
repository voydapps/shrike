//
//  SmallHandleTests.swift
//  ShrikeUITests
//
//  Small faults around handles that end late: an old full-size load, the
//  List view's thumbnails, a closed viewer's timer, and ⌘Q during a contact
//  sheet. No window is shown.
//

import XCTest
import AppKit
import ImageIO
import UniformTypeIdentifiers
@testable import ShrikeUI
@testable import ShrikeCore
@testable import ShrikeEdit
@testable import ShrikeRendering

@MainActor
final class SmallHandleTests: XCTestCase {

    private var dir: URL!

    override func setUp() async throws {
        dir = TestScratch.directory.appendingPathComponent("handles-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        MetalImageView.reduceMotionOverrideForTesting = true
    }

    override func tearDown() async throws {
        MetalImageView.reduceMotionOverrideForTesting = nil
        try? FileManager.default.removeItem(at: dir)
    }

    private func jpeg(_ name: String, _ width: Int, _ height: Int) throws -> URL {
        let ctx = try XCTUnwrap(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                          space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                          bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        ctx.setFillColor(CGColor(srgbRed: 0.2, green: 0.5, blue: 0.7, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let url = dir.appendingPathComponent(name)
        let dest = try XCTUnwrap(CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(dest, ctx.makeImage()!, nil)
        XCTAssertTrue(CGImageDestinationFinalize(dest))
        return url
    }

    private func waitUntil(_ timeout: TimeInterval = TestWait.limit, _ condition: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return condition()
    }

    // MARK: Full-size loads

    func testACancelledFullSizeLoadLeavesTheNewerOneAlone() async throws {
        let url = try jpeg("large.jpg", 6000, 4000)
        let window = ViewerWindow(imageSources: [FileImageSource(url: url)], startIndex: 0, services: .makeDefault())
        defer { window.close() }
        window.setContentSize(NSSize(width: 800, height: 600))
        let view = window.contentRootForTesting.imageView
        let shown = await waitUntil { view.showsPhotoNotStandIn && view.sourcePixelSize != nil && window.displayedItem != nil }
        XCTAssertTrue(shown)
        view.setPixelScale(1.5, anchor: nil)
        let old = try XCTUnwrap(window.fullResTask, "a load starts past the texture")
        window.cancelFullResolution()
        window.requestFullResolutionIfNeeded()
        let new = try XCTUnwrap(window.fullResTask)
        XCTAssertNotEqual(old, new)
        await old.value
        XCTAssertTrue(window.fullResTask == new || view.isShowingFullResolution, "the newer load can still be cancelled")
        window.cancelFullResolution()
        XCTAssertTrue(new.isCancelled || view.isShowingFullResolution)
    }

    // MARK: List thumbnails

    func testARowThatScrollsAwayCancelsItsThumbnail() async throws {
        for index in 0..<3 { _ = try jpeg("p\(index).jpg", 64, 48) }
        let browser = BrowserWindowController(services: .makeDefault(), initialFolder: dir)
        defer { browser.close() }
        let content = browser.contentController
        let listed = await waitUntil { content.visibleItems.count == 3 }
        XCTAssertTrue(listed)
        content.setMode(.list)
        let table = content.tableViewForTesting
        let column = try XCTUnwrap(table.tableColumns.first { $0.identifier.rawValue == "col.thumb" })
        let cell = try XCTUnwrap(content.tableView(table, viewFor: column, row: 0))
        let thumbnail = try XCTUnwrap(cell.subviews.compactMap { $0 as? ListThumbnailView }.first)
        let load = try XCTUnwrap(thumbnail.loadTask, "the row holds its load")
        let row = NSTableRowView()
        row.addSubview(cell)
        content.tableView(table, didRemove: row, forRow: 0)
        XCTAssertTrue(load.isCancelled)
        XCTAssertNil(thumbnail.loadTask)
    }

    func testAThumbnailViewThatGoesAwayCancelsItsLoad() async {
        let load = Task<Void, Never> { while !Task.isCancelled { await Task.yield() } }
        autoreleasepool {
            let view = ListThumbnailView()
            view.loadTask = load
        }
        await load.value   // ends only when it is cancelled
        XCTAssertTrue(load.isCancelled)
    }

    // MARK: The closed viewer's timer

    func testAWaitingTimerDoesNotKeepAClosedViewersContent() async {
        weak var content: ViewerContentView?
        autoreleasepool {
            let view = ViewerContentView(services: .makeDefault())
            view.kickIdleTimer()
            view.releaseImages()
            content = view
        }
        let start = Date()
        let freed = await waitUntil(1.5) { content == nil }
        XCTAssertTrue(freed, "still alive after \(Date().timeIntervalSince(start)) s")
    }

    // MARK: Quit during a contact sheet

    private func exporting() async throws -> (BrowserWindowController, URL) {
        for index in 0..<30 { _ = try jpeg("c\(index).jpg", 64, 48) }
        let browser = BrowserWindowController(services: .makeDefault(), initialFolder: dir)
        let listed = await waitUntil { browser.contentController.visibleItems.count == 30 }
        XCTAssertTrue(listed)
        let pdf = dir.appendingPathComponent("sheet.pdf")
        browser.exportContactSheet(browser.contentController.visibleItems.map(\.group),
                                   options: ContactSheetOptions(title: "T", settings: PrintSettingsStore(defaults: makeTestDefaults()).load()), to: pdf)
        return (browser, pdf)
    }

    private func halfFiles() throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: dir.path).filter { $0.hasSuffix(".tmp") }
    }

    /// Asked at once, about the contact sheet; Cancel leaves it running.
    func testQuitAsksAboutAContactSheetByName() async throws {
        let (browser, pdf) = try await exporting()
        defer { browser.close() }
        let coordinator = WindowCoordinator()
        XCTAssertEqual(coordinator.quitPlan, .later)
        var asked = ""
        coordinator.quitAlertResponder = { _, information in asked = information; return 1 }
        let quits = await coordinator.prepareToQuit()
        XCTAssertFalse(quits)
        XCTAssertTrue(asked.contains("A contact sheet is being made."), asked)
        XCTAssertFalse(asked.contains("Trash") || asked.contains("Photos that are already done"), asked)
        await browser.waitForContactSheet()
        XCTAssertTrue(FileManager.default.fileExists(atPath: pdf.path))
        XCTAssertEqual(coordinator.quitPlan, .now, "nothing left to ask about")
        XCTAssertFalse(WindowCoordinator.hasShortWork(ActiveWork.shared.snapshot()))
    }

    /// Quit Anyway stops it at once and leaves no half file.
    func testQuitAnywayStopsTheContactSheet() async throws {
        let (browser, pdf) = try await exporting()
        defer { browser.close() }
        let coordinator = WindowCoordinator()
        coordinator.quitAlertResponder = { _, _ in 0 }
        coordinator.writeTimeoutResponder = { XCTFail("no wait"); return 0 }
        let start = Date()
        let quits = await coordinator.prepareToQuit()
        XCTAssertTrue(quits)
        perfAssertLessThan(Date().timeIntervalSince(start), 5)
        await browser.waitForContactSheet()
        XCTAssertEqual(try halfFiles(), [])
        XCTAssertFalse(FileManager.default.fileExists(atPath: pdf.path))
    }
}

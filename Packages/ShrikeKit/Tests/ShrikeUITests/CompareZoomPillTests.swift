//
//  CompareZoomPillTests.swift
//  ShrikeUITests
//
//  Spec 28 §14 Compare: each pane's zoom pill (text, spoken form, place,
//  hidden with no photo) and the broken pane keeping its controls. Also
//  what a pane does when its photo goes or changes, and what the window
//  forgets with its folder. The Compare window is never shown here.
//

import AppKit
import XCTest
@testable import ShrikeCore
@testable import ShrikeEdit
@testable import ShrikeIO
@testable import ShrikeUI

@MainActor
final class CompareZoomPillTests: XCTestCase {

    func testTextAndSpokenForm() {
        XCTAssertEqual(CompareZoomPill.text(pixelScale: 0.24), "24 %")
        XCTAssertEqual(CompareZoomPill.text(pixelScale: 1), "100 %")
        XCTAssertEqual(CompareZoomPill.text(pixelScale: 2.004), "200 %")
        XCTAssertEqual(CompareZoomPill.spoken(pixelScale: 0.24), "Zoom 24 percent")
        XCTAssertEqual(CompareZoomPill.percent(pixelScale: 0.125), 13)
    }

    func testHiddenWithoutAPhoto() {
        XCTAssertNil(CompareZoomPill.shownScale(hasImage: false, pixelScale: 1))
        XCTAssertNil(CompareZoomPill.shownScale(hasImage: true, pixelScale: .nan))
        XCTAssertEqual(CompareZoomPill.shownScale(hasImage: true, pixelScale: 0.5), 0.5)
    }

    func testPillLookAndPlace() {
        let pane = ComparePaneView(frame: NSRect(x: 0, y: 0, width: 600, height: 400))
        pane.layoutSubtreeIfNeeded()
        XCTAssertTrue(pane.zoomPill.isHidden, "no photo yet")
        pane.zoomPill.setPixelScale(0.24)
        pane.zoomPill.isHidden = false
        pane.layoutSubtreeIfNeeded()
        XCTAssertEqual(pane.zoomPill.text, "24 %")
        XCTAssertEqual(pane.zoomPill.accessibilityLabel(), "Zoom 24 percent")
        XCTAssertEqual(pane.zoomPill.fontForTesting?.pointSize, ChromeTypography.size(11))
        XCTAssertTrue(pane.zoomPill.isKind(of: HUDSurfaceView.self), "the viewer zoom HUD's surface")
        let frame = pane.zoomPill.frame
        XCTAssertEqual(frame.maxX, 600 - CompareZoomPill.inset, accuracy: 0.5, "right edge")
        XCTAssertGreaterThanOrEqual(frame.minY, pane.footer.frame.maxY, "above the footer strip")
        XCTAssertLessThan(frame.minY, pane.footer.frame.maxY + 20, "at the bottom")
        XCTAssertGreaterThan(frame.width, 20)
    }

    /// Spec 28 §14: a broken pane keeps Keep photo and the arrows, in place and
    /// working; the error text stays centred; there is no zoom to show.
    func testBrokenPaneKeepsItsControls() {
        let pane = ComparePaneView(frame: NSRect(x: 0, y: 0, width: 600, height: 400))
        var previous = 0, next = 0, keep = 0
        pane.onPrevious = { previous += 1 }
        pane.onNext = { next += 1 }
        pane.onKeep = { keep += 1 }
        pane.isFocused = true   // the controls show on the focused or hovered pane
        pane.setReference(false, canPrevious: true, canNext: true)
        pane.layoutSubtreeIfNeeded()
        let before = pane.paneControlsForTesting.map { $0.convert($0.bounds, to: pane) }
        pane.showError(CompareFooter.errorText("broken.jpg"))
        pane.layoutSubtreeIfNeeded()
        XCTAssertEqual(pane.errorLabel.stringValue, "Can't open “broken.jpg”.")
        XCTAssertFalse(pane.errorLabel.isHidden)
        XCTAssertEqual(pane.errorLabel.frame.midX, 300, accuracy: 1)
        XCTAssertTrue(pane.zoomPill.isHidden)
        let controls = pane.paneControlsForTesting
        XCTAssertEqual(controls.map { $0.convert($0.bounds, to: pane) }, before, "in their place")
        for control in controls {
            XCTAssertFalse(control.isHiddenOrHasHiddenAncestor)
            XCTAssertTrue(control.isEnabled)
            control.performClick(nil)
        }
        XCTAssertEqual([previous, keep, next], [1, 1, 1])
    }

    // MARK: The window (never ordered in)

    private var root: URL!

    /// `name` in `folder`, `wide` or upright.
    private func photo(_ name: String, in folder: String, wide: Bool = true) throws -> ImageGroup {
        let dir = root.appendingPathComponent(folder, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent(name)
        let to = try XCTUnwrap(CGImageDestinationCreateWithURL(url as CFURL, "public.jpeg" as CFString, 1, nil))
        CGImageDestinationAddImage(to, SaveFlowTests.image(width: wide ? 160 : 80, height: wide ? 80 : 160), nil)
        XCTAssertTrue(CGImageDestinationFinalize(to))
        return ImageGroup(primary: url)
    }

    private func open(_ list: [ImageGroup], _ shown: [Int]) async throws -> CompareWindow {
        CompareWindow.presentsWindows = false
        var services = ShrikeServices.makeDefault()
        services.backupStore = BackupStore(root: root.appendingPathComponent("Backups", isDirectory: true))
        let window = CompareWindow.open(CompareRequest(list: list, shown: shown, truncated: false), services: services, origin: nil, frame: nil)
        let bin = root!
        window.fileOps = FileOps(metadata: nil, backups: nil, watchers: nil, trashItem: { url in
            let to = bin.appendingPathComponent(UUID().uuidString)
            try FileManager.default.moveItem(at: url, to: to)
            return to
        })
        await window.waitUntilSeen()
        return window
    }

    private func names(_ window: CompareWindow) -> [String] {
        window.panes.map { window.list.indices.contains($0.index) ? window.list[$0.index].primary.lastPathComponent : "-" }
    }

    override func setUp() async throws {
        root = TestScratch.directory.appendingPathComponent("compare-\(UUID().uuidString)", isDirectory: true)
        ViewerWindow.orientationWriteDelay = .milliseconds(20)
    }

    override func tearDown() async throws {
        CompareWindow.current?.close()
        CompareWindow.presentsWindows = true
        ViewerWindow.orientationWriteDelay = .milliseconds(500)
        try? FileManager.default.removeItem(at: root)
    }

    func testBothPanesOfATrashedPhotoMoveOn() async throws {
        let list = try ["a", "b", "c", "d"].map { try photo("\($0).jpg", in: "one") }
        let window = try await open(list, [1, 1])
        window.focus(1)
        window.trashFocused()
        XCTAssertEqual(Set(names(window)), ["c.jpg", "d.jpg"])
        await window.waitForPendingTrash()
        await window.waitUntilSeen()
        for (slot, pane) in window.panes.enumerated() {
            let url = window.list[pane.index].primary, end = Date().addingTimeInterval(8)
            while pane.loadedURL != url, Date() < end { try await Task.sleep(for: .milliseconds(10)) }
            XCTAssertEqual(pane.loadedURL, url, "pane \(slot) shows the photo that it stands for")
        }
        // One photo is left for two panes: one of them closes.
        let last = try await open(Array(list.suffix(2)), [0, 0])
        last.trashFocused()
        XCTAssertEqual(names(last), ["d.jpg"])
        await last.waitForPendingTrash()
    }

    func testUndoOfTheFolderBeforeIsGone() async throws {
        let first = try ["a", "b", "c"].map { try photo("\($0).jpg", in: "one") }, second = try ["a", "b"].map { try photo("\($0).jpg", in: "two") }
        var window = try await open(first, [0, 1])
        window.rotateFocused(.rotate(quarters: 1))
        await window.waitForOrientationWrites()
        window.focus(1)
        window.trashFocused()
        await window.waitForPendingTrash()
        XCTAssertTrue(window.compareUndoManager.canUndo)
        XCTAssertNotNil(window.toastHost.content)
        // The same folder again: nothing is lost.
        window = try await open([first[0], first[2]], [0, 1])
        XCTAssertTrue(window.compareUndoManager.canUndo)
        // A turn that is still on its way, and another folder.
        window.rotateFocused(.rotate(quarters: 1))
        window = try await open(second, [0, 1])
        await window.waitForOrientationWrites()
        await window.waitForPendingTrash()
        XCTAssertFalse(window.compareUndoManager.canUndo)
        XCTAssertNil(window.toastHost.content, "nothing is said of the folder before")
        window.rotateFocused(.rotate(quarters: 1))
        await window.waitForOrientationWrites()
        XCTAssertTrue(window.compareUndoManager.canUndo)
    }

    /// The Undo of a Trash is still at work when the window gets another folder.
    func testAPhotoPutBackLateStaysOutOfAnotherFolder() async throws {
        let first = try ["a", "b", "c"].map { try photo("\($0).jpg", in: "one") }, second = try ["d", "e"].map { try photo("\($0).jpg", in: "two") }
        var window = try await open(first, [0, 1])
        window.trashFocused()
        await window.waitForPendingTrash()
        window.compareUndoManager.undo()
        window = try await open(second, [0, 1])
        await window.waitForPendingTrash()
        XCTAssertTrue(FileManager.default.fileExists(atPath: first[0].primary.path))
        XCTAssertEqual(window.list, second)
        XCTAssertEqual(names(window), ["d.jpg", "e.jpg"])
        XCTAssertFalse(window.compareUndoManager.canUndo)
    }

    /// The same for an Undo of a turn that is refused because the disk is away.
    func testARefusedUndoStaysOutOfAnotherFolder() async throws {
        let volumes = root.appendingPathComponent("Volumes/usb", isDirectory: true)
        FileOps.volumes = root.appendingPathComponent("Volumes").standardizedFileURL.path + "/"
        defer { FileOps.volumes = "/Volumes/" }
        let first = try ["a", "b"].map { try photo("\($0).jpg", in: "Volumes/usb") }, second = try ["d", "e"].map { try photo("\($0).jpg", in: "two") }
        var window = try await open(first, [0, 1])
        window.rotateFocused(.rotate(quarters: 1))
        await window.waitForOrientationWrites()
        XCTAssertTrue(window.compareUndoManager.canUndo)
        try FileManager.default.moveItem(at: volumes, to: root.appendingPathComponent("away"))
        window.compareUndoManager.undo()
        window = try await open(second, [0, 1])
        await window.waitForOrientationWrites()
        XCTAssertFalse(window.compareUndoManager.canUndo)
    }

    /// Another window saved or reverted the photo (said), or another app wrote it (seen with the keys).
    func testAPaneDrawsNewContent() async throws {
        let list = try ["a", "b"].map { try photo("\($0).jpg", in: "one") }, window = try await open(list, [0, 1])
        func isWide() -> Bool? { window.panes[0].view.imageView.image.map { $0.width > $0.height } }
        for (step, wide) in [("said", false), ("keys", true)] {
            _ = try photo("a.jpg", in: "one", wide: wide)
            if step == "said" { SwappedPhotos.announce([list[0].primary]) } else { window.becomeKey() }
            let end = Date().addingTimeInterval(8)
            while isWide() != wide, Date() < end { try await Task.sleep(for: .milliseconds(10)) }
            XCTAssertEqual(isWide(), wide, step)
        }
    }
}

//
//  RenameToAListedNameTests.swift
//  ShrikeUITests
//
//  A photo gets the name of one that is still listed though its file is gone:
//  another program took it away, and nobody has told the window. The name is
//  then listed once, for the renamed photo. No window is shown.
//

import XCTest
import AppKit
import ImageIO
@testable import ShrikeUI
@testable import ShrikeCore
@testable import ShrikeEdit
@testable import ShrikeIO

@MainActor
final class RenameToAListedNameTests: XCTestCase {

    private var dir: URL!
    private var store: BackupStore!
    private var stars: MetadataStore!

    override func setUp() async throws {
        let root = TestScratch.directory.appendingPathComponent("listed-name-\(UUID().uuidString.prefix(8))", isDirectory: true)
        dir = root.appendingPathComponent("Photos", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        store = BackupStore(root: root.appendingPathComponent("Backups", isDirectory: true))
        stars = try MetadataStore(databaseURL: root.appendingPathComponent("stars.sqlite"), writeFileAttributes: { false })
        ViewerWindow.orientationWriteDelay = .seconds(120)
    }

    override func tearDown() async throws {
        ViewerWindow.orientationWriteDelay = .milliseconds(500)
        try? FileManager.default.removeItem(at: dir.deletingLastPathComponent())
    }

    private func services() -> ShrikeServices {
        var services = ShrikeServices(thumbnailCache: ShrikeServices.makeDefault().thumbnailCache, metadataStore: stars)
        services.backupStore = store
        return services
    }

    private func ops() -> FileOps {
        FileOps(metadata: stars, backups: store, watchers: nil, trashItem: { throw FileOpsError.noTrash(volumeName: "NAS", url: $0) })
    }

    private func wait(_ what: String, _ condition: () async -> Bool) async {
        let deadline = Date().addingTimeInterval(20)
        while await !condition() {
            if Date() > deadline { return XCTFail("waited too long: \(what)") }
            try? await Task.sleep(for: .milliseconds(5))
        }
    }

    private func file(_ name: String) -> URL { dir.appendingPathComponent(name) }

    @discardableResult
    private func photo(_ name: String, _ width: Int) throws -> URL {
        let to = try XCTUnwrap(CGImageDestinationCreateWithURL(file(name) as CFURL, "public.jpeg" as CFString, 1, nil))
        CGImageDestinationAddImage(to, SaveFlowTests.image(width: width, height: 48), nil)
        XCTAssertTrue(CGImageDestinationFinalize(to))
        return file(name)
    }

    /// Width and orientation.
    private func look(_ name: String) -> [Int]? {
        guard let source = CGImageSourceCreateWithURL(file(name) as CFURL, nil),
              let all = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any], let width = all[kCGImagePropertyPixelWidth] as? Int else { return nil }
        return [width, all[kCGImagePropertyOrientation] as? Int ?? 1]
    }

    /// A Browser that hears nothing of its folder.
    private func opened(_ count: Int) async -> BrowserWindowController {
        let browser = BrowserWindowController(services: services(), initialFolder: dir)
        browser.fileOps = ops()
        await wait("listing") { browser.contentController.visibleItems.count == count }
        await browser.listingTask?.value
        browser.stopWatching()
        return browser
    }

    private func names(_ browser: BrowserWindowController) -> [String] { browser.contentController.visibleItems.map(\.url.lastPathComponent) }

    private func rename(_ browser: BrowserWindowController, _ name: String, to stem: String) async throws {
        let group = try XCTUnwrap(browser.contentController.allItems.first { $0.url.lastPathComponent == name }).group
        browser.rename(group, to: stem, registerUndo: true)
        await browser.waitForPendingFileWork()
        browser.stopWatching()
    }

    /// m.jpg gets the name of a photo that is gone. The list has it before m.jpg, or after it.
    private func renamed(_ stem: String) async throws -> BrowserWindowController {
        try photo("m.jpg", 100); try photo("k.jpg", 200); try photo("\(stem).jpg", 300)
        try await stars.setRating(4, for: file("m.jpg")); try await stars.setRating(1, for: file("\(stem).jpg"))
        let browser = await opened(3)
        await wait("stars") { browser.contentController.allItems.contains { $0.rating == 4 } }
        try FileManager.default.removeItem(at: file("\(stem).jpg"))
        try await rename(browser, "m.jpg", to: stem)
        return browser
    }

    func testItIsListedOnceAndIsTheRenamedPhoto() async throws {
        for stem in ["a", "z"] {
            let browser = try await renamed(stem), name = "\(stem).jpg"
            XCTAssertEqual(names(browser).sorted(), [name, "k.jpg"].sorted())
            XCTAssertEqual(browser.contentController.selectedItems.map(\.url.lastPathComponent), [name])
            XCTAssertEqual(browser.contentController.allItems.first { $0.url.lastPathComponent == name }?.rating, 4, "the stars of the renamed photo")
            // Whatever has that name in the list is the renamed photo.
            _ = browser.contentController.select(urls: browser.contentController.visibleItems.map(\.url).filter { $0.lastPathComponent == name })
            browser.perform(.rotateRight)
            await browser.waitForOrientationWrites()
            XCTAssertEqual(look(name), [100, 6], browser.toastHost.content?.message ?? "-")
            XCTAssertEqual(look("k.jpg"), [200, 1])
            browser.close()
            for name in [name, "k.jpg"] { try FileManager.default.removeItem(at: file(name)) }
        }
    }

    /// The stars are read again for that name (`photosSwapped`).
    func testThenTheStarsAreReadAgain() async throws {
        for stem in ["a", "z"] {
            let browser = try await renamed(stem), name = "\(stem).jpg"
            try await stars.setRating(5, for: file(name))
            SwappedPhotos.announce([file(name)])
            await wait("the new stars") { browser.contentController.allItems.filter { $0.url.lastPathComponent == name }.map(\.rating) == [5] }
            browser.close()
            for name in [name, "k.jpg"] { try FileManager.default.removeItem(at: file(name)) }
        }
    }

    func testThenTheFolderIsListedAgain() async throws {
        for stem in ["a", "z"] {
            let browser = try await renamed(stem), name = "\(stem).jpg", before = ReadMoment.now
            browser.reloadCurrentFolder()
            await wait("listed again") { browser.listedAt > before && self.names(browser) == [name, "k.jpg"].sorted() }
            XCTAssertEqual(browser.contentController.selectedItems.map(\.url.lastPathComponent), [name])
            browser.close()
            for name in [name, "k.jpg"] { try FileManager.default.removeItem(at: file(name)) }
        }
    }

    /// Whatever put a name into the list twice: the stars and the next listing don't end the app.
    func testAListWithADoubleIsSurvivedByTheStars() async throws {
        try photo("a.jpg", 100); try photo("k.jpg", 200)
        let browser = await opened(2)
        defer { browser.close() }
        browser.contentController.setItems(browser.contentController.allItems + browser.contentController.allItems.prefix(1))
        XCTAssertEqual(names(browser), ["a.jpg", "a.jpg", "k.jpg"])
        try await stars.setRating(5, for: file("a.jpg"))
        SwappedPhotos.announce([file("a.jpg")])
        await wait("the new stars") { browser.contentController.allItems.map(\.rating) == [5, 5, 0] }
    }

    func testAListWithADoubleIsSurvivedByTheNextListing() async throws {
        try photo("a.jpg", 100); try photo("k.jpg", 200)
        let browser = await opened(2)
        defer { browser.close() }
        browser.contentController.setItems(browser.contentController.allItems + browser.contentController.allItems.prefix(1))
        browser.reloadCurrentFolder()
        await wait("listed again") { self.names(browser) == ["a.jpg", "k.jpg"] }
    }

    func testUndoAndRedoListNothingTwice() async throws {
        let browser = try await renamed("a")
        defer { browser.close() }
        // The old name was taken and listed, and is gone again.
        try photo("m.jpg", 400)
        let before = ReadMoment.now
        browser.reloadCurrentFolder()
        await wait("listed again") { browser.listedAt > before && browser.contentController.visibleItems.count == 3 }
        await browser.listingTask?.value
        browser.stopWatching()
        try FileManager.default.removeItem(at: file("m.jpg"))
        browser.window?.undoManager?.undo()
        await browser.waitForPendingFileWork()
        XCTAssertEqual(names(browser), ["k.jpg", "m.jpg"])
        XCTAssertEqual(look("m.jpg"), [100, 1])
        browser.window?.undoManager?.redo()
        await browser.waitForPendingFileWork()
        XCTAssertEqual(names(browser), ["a.jpg", "k.jpg"])
        XCTAssertEqual(browser.contentController.allItems.first?.rating, 4)
    }

    /// Sorted by size in pixels: the place in the list is that of the renamed photo, too.
    func testTheSortValueIsThatOfTheRenamedPhoto() async throws {
        try photo("m.jpg", 100); try photo("k.jpg", 200); try photo("z.jpg", 300)
        let browser = await opened(3), was = browser.contentController.sort
        defer { browser.contentController.sort = was; browser.close() }
        browser.contentController.sort = BrowserSort(key: .dimensions, direction: .ascending)
        await browser.contentController.waitForSortRead()
        XCTAssertEqual(names(browser), ["m.jpg", "k.jpg", "z.jpg"])
        try FileManager.default.removeItem(at: file("z.jpg"))
        try await rename(browser, "m.jpg", to: "z")
        await wait("sorted") { self.names(browser) == ["z.jpg", "k.jpg"] }
    }

    /// A pair, and the RAW of that name was listed alone. And only the case of a name changes.
    func testAPairAndAChangeOfCase() async throws {
        try photo("m.jpg", 100); try Data("raw".utf8).write(to: file("m.ORF")); try Data("other".utf8).write(to: file("a.ORF"))
        let browser = await opened(2)
        defer { browser.close() }
        try FileManager.default.removeItem(at: file("a.ORF"))
        try await rename(browser, "m.jpg", to: "a")
        XCTAssertEqual(names(browser), ["a.jpg"])
        XCTAssertEqual(browser.contentController.allItems.first?.group.allURLs.map(\.lastPathComponent), ["a.jpg", "a.ORF"])
        try await rename(browser, "a.jpg", to: "A")
        XCTAssertEqual(names(browser), ["A.jpg"])
    }

    /// The RAW came after the Rename was asked for: it keeps its name and stays listed.
    func testARAWThatCameWhileTheRenameWaitedStaysListed() async throws {
        try photo("m.jpg", 100); try Data("raw".utf8).write(to: file("m.ORF"))
        let browser = await opened(1)
        defer { browser.close() }
        XCTAssertEqual(browser.contentController.allItems.first?.group.companions.count, 1)
        browser.rename(ImageGroup(primary: file("m.jpg")), to: "a", registerUndo: true)
        await browser.waitForPendingFileWork()
        await wait("m.ORF is listed") { self.names(browser).sorted() == ["a.jpg", "m.ORF"] }
        XCTAssertEqual(browser.contentController.allItems.first { $0.url.lastPathComponent == "a.jpg" }?.group.companions.count, 0)
    }

    // MARK: The viewer's list

    private func viewer(_ names: [String], at index: Int) async -> ViewerWindow {
        let viewer = ViewerWindow(groups: names.map { ImageGroup(primary: file($0)) }, startIndex: index, services: services())
        viewer.fileOps = ops()
        await wait("photo") { viewer.navCoalescer.isIdle && viewer.displayedItem?.group.primary == self.file(names[index]) && viewer.imageViewForTesting.showsPhotoNotStandIn }
        viewer.folderWatcher?.stop()
        return viewer
    }

    func testTheViewerListsItOnce() async throws {
        for stem in ["a", "z"] {
            try photo("m.jpg", 100); try photo("k.jpg", 200); try photo("\(stem).jpg", 300)
            let all = ["m.jpg", "k.jpg", "\(stem).jpg"].sorted(), viewer = await viewer(all, at: try XCTUnwrap(all.firstIndex(of: "m.jpg")))
            defer { viewer.close() }
            try FileManager.default.removeItem(at: file("\(stem).jpg"))
            viewer.rename(try XCTUnwrap(viewer.displayedItem).group, to: stem, registerUndo: true)
            await viewer.waitForPendingTrash()
            await wait("the renamed photo") { viewer.navCoalescer.isIdle && viewer.displayedItem?.group.primary == self.file("\(stem).jpg") }
            XCTAssertEqual(viewer.groups.map(\.primary.lastPathComponent).sorted(), ["k.jpg", "\(stem).jpg"].sorted())
            XCTAssertEqual(viewer.imageViewForTesting.image?.width, 100)
            for name in ["k.jpg", "\(stem).jpg"] { try FileManager.default.removeItem(at: file(name)) }
        }
    }

    /// The question of a disk without a Trash is open, and a report of the folder lists the photo again. Cancel puts it back.
    func testTheViewerListsAPhotoThatStaysOnce() async throws {
        try photo("a.jpg", 100); try photo("b.jpg", 200)
        let viewer = await viewer(["a.jpg", "b.jpg"], at: 0)
        defer { viewer.close() }
        viewer.alertResponderForTesting = { _ in
            // What the scan of the folder does while the sheet is up.
            viewer.list.insert([RemovedGroup(index: 0, group: ImageGroup(primary: self.file("a.jpg")))])
            return 1
        }
        viewer.dispatch(.deleteToTrash)
        await viewer.waitForPendingTrash()
        XCTAssertEqual(viewer.groups.map(\.primary.lastPathComponent), ["a.jpg", "b.jpg"])
        await wait("shown again") { viewer.navCoalescer.isIdle && viewer.displayedItem?.group.primary == self.file("a.jpg") }
    }
}

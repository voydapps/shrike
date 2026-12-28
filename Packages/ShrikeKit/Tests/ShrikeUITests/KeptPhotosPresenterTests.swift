//
//  KeptPhotosPresenterTests.swift
//  ShrikeUITests
//
//  The questions about photos that exist only in the backups, answered
//  without showing them; the queue of the launch notices; and the way there
//  and back through a real store. No window is shown.
//

import XCTest
import AppKit
@testable import ShrikeUI
@testable import ShrikeCore
@testable import ShrikeIO

@MainActor
final class KeptPhotosPresenterTests: XCTestCase {

    private var root: URL!
    private var window: NSWindow!

    override func setUp() async throws {
        root = TestScratch.directory.appendingPathComponent("kept-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("Trips"), withIntermediateDirectories: true)
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 400), styleMask: [.titled], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        RenameRecoveryPresenter.resetForTesting()
        RenameRecoveryPresenter.hostForTesting = { [window] in window }
        RenameRecoveryPresenter.gap = .milliseconds(50)
    }

    override func tearDown() async throws {
        RenameRecoveryPresenter.resetForTesting()
        KeptPhotosPresenter.presentForTesting = nil
        RenameRecoveryPresenter.hostForTesting = nil
        RenameRecoveryPresenter.gap = .seconds(10)
        try? FileManager.default.removeItem(at: root)
    }

    private actor Log {
        var putBack: [String] = [], released: [String] = []
        func put(_ names: [String]) { putBack += names }
        func release(_ names: [String]) { released += names }
    }

    private func work(_ log: Log) -> KeptPhotosPresenter.Work {
        .init(putBack: { photos in
            await log.put(photos.map(\.name))
            return photos.map { ($0, .back([$0.folder.appendingPathComponent($0.name)])) }
        }, release: { await log.release($0.map(\.name)) }, keepNew: { await log.release([$0.name]); return true })
    }

    private func photo(_ name: String, _ state: HeldPhoto.State = .missing) -> KeptPhoto {
        KeptPhoto.group([HeldPhoto(id: UUID(), photo: UUID(), url: URL(fileURLWithPath: "/T/Trips/" + name), heldSince: Date(), byteSize: 1,
                                   state: state, missingDisk: nil)])[0]
    }

    private func waitUntil(_ timeout: TimeInterval = TestWait.limit, _ condition: () async -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if await condition() { return true }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return await condition()
    }

    private func press(_ alert: NSAlert, _ title: String) -> NSApplication.ModalResponse {
        let index = alert.buttons.firstIndex { $0.accessibilityTitle() == title }
        XCTAssertNotNil(index, "\(title) in \(alert.buttons.map(\.title))")
        return NSApplication.ModalResponse(rawValue: NSApplication.ModalResponse.alertFirstButtonReturn.rawValue + (index ?? 0))
    }

    // MARK: Answers

    func testEachAnswerDoesWhatItSays() async throws {
        let cases: [(HeldPhoto.State, [String], put: Int, released: Int)] = [
            (.missing, ["Put Back"], 1, 0), (.missing, ["Not Now"], 0, 0),
            (.missing, ["Don't Put Back…", "Delete Later"], 0, 1), (.missing, ["Don't Put Back…", "Cancel"], 0, 0),
            (.nameTaken, ["Keep Both"], 1, 0), (.nameTaken, ["Keep New One"], 0, 1), (.nameTaken, ["Not Now"], 0, 0),
            (.folderUnavailable, ["OK"], 0, 0),
        ]
        for (state, presses, put, released) in cases {
            let log = Log(), defaults = makeTestDefaults()
            var left = presses, ended = false
            KeptPhotosPresenter.presentForTesting = { [unowned self] alert in self.press(alert, left.removeFirst()) }
            KeptPhotosPresenter.presentAtLaunch([photo("a.jpg", state)], work: work(log), defaults: defaults)
            RenameRecoveryPresenter.enqueue { _, done in ended = true; done() }
            let next = await waitUntil { ended }
            XCTAssertTrue(next, "the next notice comes")
            XCTAssertEqual(left, [], "\(state) \(presses)")
            let counts = await (log.putBack.count, log.released.count)
            XCTAssertEqual(counts.0, put, "\(state) \(presses)")
            XCTAssertEqual(counts.1, released, "\(state) \(presses)")
            RenameRecoveryPresenter.resetForTesting()
        }
    }

    /// ⌘Q ends the sheet with a code that is no button's: nothing happens to the photo.
    func testQuitAnswersNotNowOnEverySheet() async throws {
        for state in [HeldPhoto.State.missing, .nameTaken, .folderUnavailable] {
            let question = KeptPhotosNotice.question(photo("a.jpg", state), days: 30)
            XCTAssertEqual(KeptPhotosPresenter.answer(.abort, question), .notNow)
            XCTAssertEqual(KeptPhotosPresenter.answer(.stop, question), .notNow)
            let alert = KeptPhotosPresenter.makeQuestionAlert(question)
            XCTAssertFalse(alert.window.preventsApplicationTerminationWhenModal)
            XCTAssertEqual(alert.alertStyle, .informational)
        }
        let log = Log()
        KeptPhotosPresenter.presentForTesting = { _ in .abort }
        KeptPhotosPresenter.presentAtLaunch([photo("a.jpg"), photo("b.jpg")], work: work(log), defaults: makeTestDefaults())
        try? await Task.sleep(for: .milliseconds(60))   // on purpose: something that must not happen
        let counts = await (log.putBack.count, log.released.count)
        XCTAssertEqual(counts.0 + counts.1, 0)
    }

    func testReturnAndEscape() {
        let missing = KeptPhotosPresenter.makeQuestionAlert(KeptPhotosNotice.question(photo("a.jpg"), days: 30))
        XCTAssertEqual(missing.buttons.first { $0.keyEquivalent == "\r" }?.accessibilityTitle(), "Put Back")
        XCTAssertEqual(missing.buttons.first { $0.keyEquivalent == "\u{1b}" }?.accessibilityTitle(), "Not Now")
        let taken = KeptPhotosPresenter.makeQuestionAlert(KeptPhotosNotice.question(photo("a.jpg", .nameTaken), days: 30))
        XCTAssertEqual(taken.buttons.first { $0.keyEquivalent == "\r" }?.accessibilityTitle(), "Not Now", "Return changes nothing")
    }

    // MARK: The list

    func testTheList() throws {
        let photos = [photo("a.jpg"), photo("b.jpg", .nameTaken), photo("c.jpg", .folderUnavailable), photo("d.jpg"), photo("e.jpg"), photo("f.jpg"), photo("g.jpg")]
        let (alert, list) = KeptPhotosPresenter.makeListAlert(photos)
        XCTAssertEqual(alert.messageText, "7 photos are safe in Shrike's backups")
        XCTAssertEqual(list.ticked.map(\.name), ["a.jpg", "d.jpg", "e.jpg", "f.jpg", "g.jpg"], "only those whose name is free")
        XCTAssertEqual(list.frame.size, NSSize(width: 400, height: 220), "five rows, then it scrolls")
        XCTAssertTrue(list.hasVerticalScroller)
        let actions = alert.buttons.filter { ["Put Back", "Don't Put Back…"].contains($0.accessibilityTitle() ?? "") }
        XCTAssertEqual(actions.map(\.isEnabled), [true, true])
        for row in list.rows where row.state == .on { row.performClick(nil) }
        XCTAssertEqual(actions.map(\.isEnabled), [false, false], "nothing ticked")
        list.rows[1].performClick(nil)
        XCTAssertEqual(list.ticked.map(\.name), ["b.jpg"])
        XCTAssertEqual(actions.map(\.isEnabled), [true, true])
        XCTAssertEqual(list.rows[1].accessibilityLabel(), "b.jpg, /T/Trips, Another photo has this name. It comes back with a number.")
        XCTAssertFalse(KeptPhotosPresenter.makeListAlert([photos[0]]).list.hasVerticalScroller)
    }

    // MARK: The queue

    func testNeverTwoNoticesAtOnce() async throws {
        var order: [String] = [], finish: (@MainActor () -> Void)?
        RenameRecoveryPresenter.hostForTesting = { nil }
        RenameRecoveryPresenter.enqueue { _, done in order.append("kept"); finish = done }
        RenameRecoveryPresenter.enqueue { _, done in order.append("rename"); done() }
        XCTAssertEqual(order, [], "no window: both wait")
        RenameRecoveryPresenter.hostForTesting = { [window] in window }
        RenameRecoveryPresenter.tryPresent()
        RenameRecoveryPresenter.tryPresent()
        XCTAssertEqual(order, ["kept"])
        try? await Task.sleep(for: .milliseconds(120))   // on purpose: longer than the gap, and it must still wait
        RenameRecoveryPresenter.tryPresent()
        XCTAssertEqual(order, ["kept"], "the first is still up")
        finish?()
        XCTAssertEqual(order, ["kept"], "not at once: its toast is still there")
        let second = await waitUntil { order == ["kept", "rename"] }
        XCTAssertTrue(second)
    }

    // MARK: Through a real store

    /// A cut-off Replace leaves a RAW + JPEG pair only in the backups.
    private func cutOff(_ store: BackupStore, metadata: MetadataStore) async throws -> URL {
        let folder = root.appendingPathComponent("Trips"), source = root.appendingPathComponent("Card")
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        for ext in ["jpg", "CR3"] {
            try Data("old \(ext)".utf8).write(to: folder.appendingPathComponent("IMG_1.\(ext)"))
            try Data("new \(ext)".utf8).write(to: source.appendingPathComponent("IMG_1.\(ext)"))
        }
        let ops = FileOps(metadata: metadata, backups: store, watchers: nil, trashItem: { throw FileOpsError.noTrash(volumeName: "NAS", url: $0) },
                          copyFile: { try FileManager.default.copyItem(at: $0, to: $1) }, sameVolume: { _, _ in false },
                          removeFile: { try FileManager.default.removeItem(at: $0) },
                          checkpoint: { step, _ in if step == .place || step == .putBack { throw POSIXError(.EIO) } })
        let group = try XCTUnwrap(ImageGrouping.group([source.appendingPathComponent("IMG_1.jpg"), source.appendingPathComponent("IMG_1.CR3")], options: .default).first)
        for try await _ in ops.copy([group], to: folder, conflicts: .always(.replace)) {}
        return folder
    }

    func testPutBackAndReleaseThroughTheStore() async throws {
        let store = BackupStore(root: root.appendingPathComponent("Backups")), metadata = ShrikeServices.makeDefault().metadataStore
        let folder = try await cutOff(store, metadata: metadata)
        var kept = KeptPhoto.group(await store.heldPhotos())
        XCTAssertEqual(kept.map(\.fullName), ["IMG_1.jpg with its RAW file"])
        XCTAssertEqual(kept[0].files.count, 2)
        // Another photo takes the JPEG's name: both files come back under one new name.
        try Data("someone else".utf8).write(to: folder.appendingPathComponent("IMG_1.jpg"))
        kept = KeptPhoto.group(await store.heldPhotos())
        XCTAssertEqual(kept[0].state, .nameTaken)
        let work = KeptPhotosPresenter.Work.real(store, ratings: metadata)
        let results = await work.putBack(kept)
        guard case .back(let urls)? = results.first?.result else { return XCTFail("\(results)") }
        XCTAssertEqual(urls.map(\.lastPathComponent), ["IMG_1 2.jpg", "IMG_1 2.CR3"], "the shown file first")
        XCTAssertEqual(try String(contentsOf: folder.appendingPathComponent("IMG_1.jpg"), encoding: .utf8), "someone else")
        var left = await store.heldPhotos()
        XCTAssertEqual(left.count, 0)
        // Again: not there any more, and that is what is said.
        let again = await work.putBack(kept)
        XCTAssertEqual(again.first?.result, .gone)
        // Folder gone: still kept, with the reason.
        try FileManager.default.removeItem(at: root.appendingPathComponent("Card"))
        try FileManager.default.removeItem(at: folder)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        _ = try await cutOff(store, metadata: metadata)
        kept = KeptPhoto.group(await store.heldPhotos())
        try FileManager.default.removeItem(at: folder)
        let failed = await work.putBack(kept)
        guard case .stillKept(let reason)? = failed.first?.result else { return XCTFail("\(failed)") }
        XCTAssertNotNil(reason)
        await work.release(kept)
        left = await store.heldPhotos()
        XCTAssertEqual(left.count, 0, "a normal backup from now on")
    }

    /// The question waited for hours, and the new photo is gone meanwhile:
    /// the kept copy is the only one, whatever the old text said.
    func testAnOldQuestionNeverGivesAwayTheOnlyCopy() async throws {
        for goneBefore in [true, false] {   // gone before the sheet shows, or while it is open
            let store = BackupStore(root: root.appendingPathComponent("Backups-\(goneBefore)")), metadata = ShrikeServices.makeDefault().metadataStore
            let folder = try await cutOff(store, metadata: metadata)
            for ext in ["jpg", "CR3"] { try Data("the new one".utf8).write(to: folder.appendingPathComponent("IMG_1.\(ext)")) }
            let kept = KeptPhoto.group(await store.heldPhotos())
            XCTAssertEqual(kept.map(\.state), [.nameTaken])
            let removeNew = { for ext in ["jpg", "CR3"] { try? FileManager.default.removeItem(at: folder.appendingPathComponent("IMG_1.\(ext)")) } }
            var shown: [String] = []
            KeptPhotosPresenter.presentForTesting = { [unowned self] alert in
                shown.append(alert.messageText)
                guard alert.buttons.contains(where: { $0.accessibilityTitle() == "Keep New One" }) else { return .abort }
                removeNew()
                return self.press(alert, "Keep New One")
            }
            RenameRecoveryPresenter.resetForTesting()
            RenameRecoveryPresenter.hostForTesting = { nil }
            KeptPhotosPresenter.presentAtLaunch(kept, work: .real(store, ratings: metadata), defaults: makeTestDefaults())
            if goneBefore { removeNew() }
            RenameRecoveryPresenter.hostForTesting = { [window] in window }
            RenameRecoveryPresenter.tryPresent()
            let asked = await waitUntil { shown.last?.hasPrefix("Your photo “IMG_1.jpg”") == true }
            XCTAssertTrue(asked, "gone before \(goneBefore): \(shown)")
            XCTAssertEqual(shown.count, goneBefore ? 1 : 2)
            let left = await store.heldPhotos()
            XCTAssertEqual(left.count, 2, "still kept, without a clock")
            for name in ["Trips"] { try? FileManager.default.removeItem(at: root.appendingPathComponent(name)) }
            try FileManager.default.createDirectory(at: root.appendingPathComponent("Trips"), withIntermediateDirectories: true)
        }
    }

    /// Two sheets about one photo: the second answer finds it back in its folder.
    func testPuttingAPhotoBackTwiceIsNoError() async throws {
        let store = BackupStore(root: root.appendingPathComponent("Backups")), metadata = ShrikeServices.makeDefault().metadataStore
        _ = try await cutOff(store, metadata: metadata)
        let kept = KeptPhoto.group(await store.heldPhotos()), work = KeptPhotosPresenter.Work.real(store, ratings: metadata)
        for round in 1...2 {
            var ended = false
            RenameRecoveryPresenter.toastHost(in: window)?.dismiss()
            KeptPhotosPresenter.act(.putBack, kept, on: window, work: work) { ended = true }
            let done = await waitUntil { ended }
            XCTAssertTrue(done)
            XCTAssertEqual(RenameRecoveryPresenter.toastHost(in: window)?.content?.message, "“IMG_1.jpg” is back in “Trips”.", "round \(round)")
            XCTAssertEqual(RenameRecoveryPresenter.toastHost(in: window)?.content?.kind, .text)
        }
    }

    /// The photo came back by itself while the question was open.
    func testPuttingBackAPhotoThatIsThereAlready() async throws {
        let store = BackupStore(root: root.appendingPathComponent("Backups")), metadata = ShrikeServices.makeDefault().metadataStore
        let folder = try await cutOff(store, metadata: metadata)
        let kept = KeptPhoto.group(await store.heldPhotos()), other = photo("m.jpg")
        for ext in ["jpg", "CR3"] { try Data("old \(ext)".utf8).write(to: folder.appendingPathComponent("IMG_1.\(ext)")) }
        await store.settleHeldUnderGate()
        // The name was another photo's before: that one is no proof that this one is back.
        let taken = HeldPhoto(id: UUID(), photo: UUID(), url: folder.appendingPathComponent("IMG_1.jpg"), heldSince: Date(), byteSize: 1, state: .nameTaken, missingDisk: nil)
        for (photos, text) in [(KeptPhoto.group([taken]), "Couldn't put back “IMG_1.jpg”. This photo is not in Shrike's backups any more."),
                               (kept, "“IMG_1.jpg” is already in “Trips”."),
                               (kept + [other], "1 photo is already in its folder. 1 is not in Shrike's backups any more.")] {
            var ended = false
            KeptPhotosPresenter.act(.putBack, photos, on: window, work: .real(store, ratings: metadata)) { ended = true }
            let done = await waitUntil { ended }
            XCTAssertTrue(done)
            let toast = RenameRecoveryPresenter.toastHost(in: window)?.content
            XCTAssertEqual(toast?.message, text)
            XCTAssertEqual(toast?.kind, text.hasPrefix("“") ? .text : .error)
        }
    }

    // MARK: Settings

    func testDeleteAllNamesTheKeptPhotosFirst() {
        XCTAssertFalse(EditingTab.DeleteAllCopy(bytes: 1000).information.contains("only in these backups"))
        XCTAssertTrue(EditingTab.DeleteAllCopy(bytes: 1000).information.contains("Your photos are not changed."))
        let one = EditingTab.DeleteAllCopy(bytes: 1000, kept: [photo("a.jpg")]).information
        XCTAssertTrue(one.hasPrefix("1 photo exists only in these backups. It will be gone for good. To put it back first, choose Cancel and then Kept Photos…. This frees "), one)
        XCTAssertTrue(EditingTab.DeleteAllCopy(bytes: 1000, kept: [photo("a.jpg"), photo("b.jpg")]).information.contains("Your other photos are not changed."))
    }
}

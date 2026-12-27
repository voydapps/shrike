//
//  RandomPhotoWorkTests.swift
//  ShrikeUITests
//
//  Many random steps by three Browsers, a viewer, a Batch and "another program" in two folders.
//  Each photo is known by its own long side, whatever its name is and however it is turned.
//  Checked after every step: only photos that were listed or shown (or that the step is about) changed or moved;
//  an ordinary press is not refused; every photo and the first version of every photo is somewhere.
//
//  RANDOM_SEEDS=1,2,3 RANDOM_STEPS=400 choose more than the short run.
//

import XCTest
import AppKit
import ImageIO
@testable import ShrikeUI
@testable import ShrikeCore
@testable import ShrikeEdit
@testable import ShrikeIO

@MainActor
final class RandomPhotoWorkTests: XCTestCase {

    private struct Dice: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
    }

    /// A file on the disk: which photo, and its bytes.
    private struct Found: Equatable { let path: String; let id: Int; let bytes: Data }

    /// A Browser, and which photo was at each name when it was listed.
    @MainActor private final class Window {
        let browser: BrowserWindowController, folder: URL
        var listed: [URL: Int] = [:]
        /// The file that was at the name then. A photo with two files is only excused when this one is not there any more.
        var files: [URL: FileStamp] = [:]
        var listedAt = ReadMoment.now, listedStep = -1
        /// Photos its Undo and Redo may touch.
        var mine: Set<Int> = []
        /// Known to be refused once, see `lastTaken`.
        var refusedOnce: Set<Int> = []
        init(_ browser: BrowserWindowController, _ folder: URL) { self.browser = browser; self.folder = folder }
    }

    private var root: URL!, dir: URL!, target: URL!, trash: URL!, limbo: URL!, backups: URL!
    private var store: BackupStore!
    private var nextID = 0
    private var firstBytes: [Int: Data] = [:]

    override func setUp() async throws { ViewerWindow.orientationWriteDelay = .seconds(120) }
    override func tearDown() async throws { ViewerWindow.orientationWriteDelay = .milliseconds(500) }

    private func folders() throws {
        root = TestScratch.directory.appendingPathComponent("random-\(UUID().uuidString.prefix(8))", isDirectory: true)
        dir = root.appendingPathComponent("A", isDirectory: true)
        target = root.appendingPathComponent("B", isDirectory: true)
        trash = root.appendingPathComponent("FakeTrash", isDirectory: true)
        limbo = root.appendingPathComponent("Limbo", isDirectory: true)
        backups = root.appendingPathComponent("Backups", isDirectory: true)
        for folder in [dir!, target!, trash!, limbo!] { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
        store = BackupStore(root: backups, retentionDays: { -1 })
        nextID = 0; firstBytes = [:]
    }

    private func ops() -> FileOps {
        let trash = trash!
        return FileOps(metadata: nil, backups: store, watchers: nil, trashItem: { url in
            let to = trash.appendingPathComponent(UUID().uuidString + "-" + url.lastPathComponent)
            try FileManager.default.moveItem(at: url, to: to)
            return to
        })
    }

    private func services() -> ShrikeServices {
        var services = ShrikeServices.makeDefault()
        services.backupStore = store
        return services
    }

    /// A photo nobody has seen, by the other program.
    private func newPhoto(at url: URL) throws {
        nextID += 1
        let to = try XCTUnwrap(CGImageDestinationCreateWithURL(url as CFURL, "public.jpeg" as CFString, 1, nil))
        CGImageDestinationAddImage(to, SaveFlowTests.image(width: 100 + nextID, height: 24), nil)
        XCTAssertTrue(CGImageDestinationFinalize(to))
        firstBytes[nextID] = try Data(contentsOf: url)
    }

    private func id(_ data: Data) -> Int {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let all = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = all[kCGImagePropertyPixelWidth] as? Int, let height = all[kCGImagePropertyPixelHeight] as? Int else { return -1 }
        return max(width, height) - 100
    }

    private var known: [Data: Int] = [:]
    /// (`Data.hashValue` looks at the first 80 bytes only.)
    private static func sum(_ data: Data) -> Int { data.reduce(5381) { ($0 &* 33) ^ Int($1) } & 0xFFFFFF }
    private func files(_ folders: [URL]) -> [Found] {
        folders.flatMap { folder in
            ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).filter { !$0.hasPrefix(".") }.compactMap { name in
                guard let bytes = try? Data(contentsOf: folder.appendingPathComponent(name)) else { return nil }
                let id = known[bytes] ?? self.id(bytes)
                known[bytes] = id
                return Found(path: folder.lastPathComponent + "/" + name, id: id, bytes: bytes)
            }
        }
    }

    /// When it has read the folder again, it reads it once more now that nothing goes on: so the photos it lists are known.
    private func settle(_ window: Window) async {
        let browser = window.browser
        await quiet(browser)
        if browser.listedAt > window.listedAt || window.listed.isEmpty {
            browser.reloadCurrentFolder()
            await quiet(browser)
            look(window)
        }
        browser.stopWatching()
    }

    private func quiet(_ browser: BrowserWindowController) async {
        for _ in 0..<50 {
            let generation = browser.folderRequestGeneration
            await browser.listingTask?.value
            try? await Task.sleep(for: .milliseconds(8))    // on purpose: a listing can follow the work
            if browser.folderRequestGeneration == generation { break }
        }
    }

    private func look(_ window: Window) {
        window.listed = [:]; window.files = [:]; window.refusedOnce = []
        window.listedAt = window.browser.listedAt
        for item in window.browser.contentController.allItems {
            if let bytes = try? Data(contentsOf: item.url) { window.listed[item.url] = id(bytes); window.files[item.url] = FileStamp(of: item.url) }
        }
    }

    private func finish(_ browser: BrowserWindowController) async {
        await browser.waitForOrientationWrites()
        await browser.waitForPendingTrash()
        await browser.waitForPendingFileWork()
        await browser.waitForOrientationWrites()
    }

    func testRandomWork() async throws {
        let environment = ProcessInfo.processInfo.environment
        let seeds = (environment["RANDOM_SEEDS"] ?? "1").split(separator: ",").compactMap { UInt64($0) }
        let steps = Int(environment["RANDOM_STEPS"] ?? "") ?? 60
        for seed in seeds { try await run(seed, steps) }
    }

    private func run(_ seed: UInt64, _ steps: Int) async throws {
        try folders()
        defer { try? FileManager.default.removeItem(at: root) }
        var dice = Dice(state: seed)
        let names = ["a.jpg", "b.jpg", "c.jpg", "d.jpg", "e.jpg", "f.jpg"]
        for name in names { try newPhoto(at: dir.appendingPathComponent(name)) }
        for name in names.prefix(4) { try newPhoto(at: target.appendingPathComponent(name)) }
        var windows: [Window] = []
        for folder in [dir!, dir!, target!] {
            let browser = BrowserWindowController(services: services(), initialFolder: folder)
            browser.fileOps = ops()
            browser.transfers.slots = DestinationSlots(defaults: makeTestDefaults())
            browser.transfers.conflictResponder = { _ in ConflictAnswer(.replace) }
            windows.append(Window(browser, folder))
        }
        for window in windows { await settle(window) }
        var viewer: ViewerWindow?, viewerMine: Set<Int> = [], viewerRefusedOnce: Set<Int> = [], lastTaken: [String: Int] = [:], copied: Set<Int> = []    // two files of one photo: which one a window means can't be told by the picture
        defer { for window in windows { window.browser.close() }; viewer?.close() }
        var story: [Int: [String]] = [:], story2: [String: [String]] = [:], counts: [String: Int] = [:], failures = 0, checked = 0, excused = 0, presses = 0, refusals = 0

        for step in 0..<steps {
            let live = [dir!, target!, trash!, limbo!]
            let before = files(live), byPath = Dictionary(uniqueKeysWithValues: before.map { ($0.path, $0) })
            var allowed: Set<Int> = [], what = "", must: [(Int, String)] = [], turns = false
            let window = windows.randomElement(using: &dice)!, browser = window.browser
            func at(_ url: URL) -> Int? { byPath[url.deletingLastPathComponent().lastPathComponent + "/" + url.lastPathComponent]?.id }
            func choose(_ window: Window, _ most: Int) -> [BrowserItem] {
                Array(window.browser.contentController.visibleItems.shuffled(using: &dice).prefix(Int.random(in: 1...most, using: &dice)))
            }
            func swap(_ folder: URL, _ name: String) throws -> Int? {
                let url = folder.appendingPathComponent(name), was = at(url)
                if FileManager.default.fileExists(atPath: url.path) { try FileManager.default.moveItem(at: url, to: limbo.appendingPathComponent("\(UUID().uuidString)-\(name)")) }
                let kept = (try FileManager.default.contentsOfDirectory(atPath: limbo.path)).sorted()
                if kept.count > 1, Bool.random(using: &dice) {
                    let from = limbo.appendingPathComponent(kept.randomElement(using: &dice)!)
                    allowed.insert(before.first { $0.path == "Limbo/" + from.lastPathComponent }?.id ?? was ?? 0)
                    try FileManager.default.moveItem(at: from, to: url)
                } else { try newPhoto(at: url) }
                return was
            }
            browser.toastHost.dismiss()
            switch Int.random(in: 0..<100, using: &dice) {
            case 0..<14:                                    // another program puts another photo at a name
                what = "swap"
                let folder = Bool.random(using: &dice) ? dir! : target!, name = names.randomElement(using: &dice)!
                if let was = try swap(folder, name) { allowed.insert(was) }
            case 14..<19:                                   // or exchanges two names
                what = "exchange"
                let folder = Bool.random(using: &dice) ? dir! : target!, two = Array(names.shuffled(using: &dice).prefix(2)).map { folder.appendingPathComponent($0) }
                if let one = at(two[0]), let other = at(two[1]) {
                    allowed = [one, other]
                    let away = folder.appendingPathComponent(".away")
                    try FileManager.default.moveItem(at: two[0], to: away); try FileManager.default.moveItem(at: two[1], to: two[0]); try FileManager.default.moveItem(at: away, to: two[1])
                }
            case 19..<59:                                   // a press in a Browser, now and then while something else happens
                turns = Bool.random(using: &dice)
                let items = choose(window, 3), races = Int.random(in: 0..<5, using: &dice) == 0
                guard !items.isEmpty else { break }
                what = "\(turns ? "turn" : "delete") \(items.map { "\($0.url.lastPathComponent)=\(window.listed[$0.url] ?? -1)" })\(races ? " racing" : "")"
                presses += 1
                _ = browser.contentController.select(urls: items.map(\.url))
                allowed = Set(items.compactMap { window.listed[$0.url] })
                window.mine.formUnion(allowed)
                if !races { must = items.compactMap { item in window.listed[item.url].flatMap { at(item.url) == $0 && !window.refusedOnce.contains($0) && (!copied.contains($0) || window.files[item.url] != nil && window.files[item.url] == FileStamp(of: item.url)) ? ($0, item.url.path) : nil } }
                    let same = items.filter { item in window.listed[item.url].map { at(item.url) == $0 } ?? false }.count
                    checked += must.count; excused += same - must.count }
                if turns { browser.perform(.rotateRight); browser.flushPendingOrientation() } else { browser.trash(browser.contentController.selectedItems) }
                if races {
                    for _ in 0..<Int.random(in: 0..<30, using: &dice) { await Task.yield() }
                    let one = items[0].url
                    // The photo may be in the middle of a write; the other program then waits.
                    if FileManager.default.fileExists(atPath: one.path), let was = try? swap(one.deletingLastPathComponent(), one.lastPathComponent) { allowed.insert(was) }
                    if let other = windows.filter({ $0 !== window }).randomElement(using: &dice), let item = other.browser.contentController.visibleItems.randomElement(using: &dice) {
                        _ = other.browser.contentController.select(urls: [item.url])
                        if let id = other.listed[item.url] { allowed.insert(id); other.mine.insert(id) }
                        other.browser.perform(.rotateRight); other.browser.flushPendingOrientation()
                    }
                }
            case 59..<71:                                   // Undo, Redo
                let undo = browser.window?.undoManager, redoes = Int.random(in: 0..<3, using: &dice) == 0
                what = redoes ? "redo \(undo?.redoActionName ?? "")" : "undo \(undo?.undoActionName ?? "")"
                allowed = window.mine
                // The Undo of a Copy, Move or Rename goes by the name, whatever is there now.
                let action = (redoes ? undo?.redoActionName : undo?.undoActionName) ?? ""
                if ["Copy", "Move", "Rename"].contains(action) { allowed.formUnion(before.map(\.id)) }
                if redoes { if undo?.canRedo == true { undo?.redo() } } else if undo?.canUndo == true { undo?.undo() }
            case 71..<77:                                   // a Batch in place
                let folder = window.folder, name = names.randomElement(using: &dice)!, url = folder.appendingPathComponent(name)
                what = "batch \(name)"
                if let id = at(url) {
                    allowed = [id]
                    let runner = BatchRunner(fileOps: ops(), backups: store)
                    var result: BatchResult?
                    for try await progress in runner.run(BatchPlan(items: [ImageGroup(primary: url)], rotate: 1, output: .inPlace)) { result = progress.result ?? result }
                    if Bool.random(using: &dice), let result { _ = try await runner.undo(result) }
                }
            case 77..<83:                                   // Rename: by name, whatever is there
                guard let item = choose(window, 1).first else { break }
                let to = "n\(Int.random(in: 0..<4, using: &dice))"
                what = "rename \(item.url.lastPathComponent) to \(to)"
                allowed = Set([window.listed[item.url], at(item.url)].compactMap { $0 })
                window.mine.formUnion(allowed)
                browser.rename(item.group, to: to, registerUndo: true)
                await finish(browser)
                // The new name can have been listed for a photo that is gone.
                let new = item.url.deletingLastPathComponent().appendingPathComponent(to + ".jpg")
                if browser.contentController.allItems.contains(where: { $0.url == new }), !browser.contentController.allItems.contains(where: { $0.url == item.url }) {
                    window.listed[new] = nil; window.files[new] = nil
                }
                // It lists the new name without reading the folder: what it says of the others is as old as before.
                for listed in browser.contentController.allItems where window.listed[listed.url] == nil {
                    if let bytes = try? Data(contentsOf: listed.url) { window.listed[listed.url] = id(bytes) }
                }
                if !browser.contentController.allItems.contains(where: { $0.url == item.url }) { window.listed[item.url] = nil }
            case 83..<91:                                   // Copy or Move with Replace: by name too
                let to = window.folder == dir ? target! : dir!, items = choose(window, 2), moves = Bool.random(using: &dice)
                guard !items.isEmpty else { break }
                what = "\(moves ? "move" : "copy") \(items.map(\.url.lastPathComponent)) to \(to.lastPathComponent)"
                let taken = items.compactMap { at(to.appendingPathComponent($0.url.lastPathComponent)) }
                allowed = Set(items.compactMap { at($0.url) } + items.compactMap { window.listed[$0.url] } + taken)
                window.mine.formUnion(allowed)
                browser.transfer(moves ? .move : .copy, items.map(\.group), to: to)
            case 91..<96:                                   // the viewer
                if viewer == nil || viewer!.groups.isEmpty || Int.random(in: 0..<4, using: &dice) == 0 {
                    viewer?.close()
                    let groups = names.map { dir.appendingPathComponent($0) }.filter { at($0) != nil }.map { ImageGroup(primary: $0) }
                    guard !groups.isEmpty else { break }
                    let new = ViewerWindow(groups: groups, startIndex: 0, services: services())
                    new.fileOps = ops()
                    viewer = new
                    viewerMine = []; viewerRefusedOnce = []
                }
                let shown = viewer!
                for _ in 0..<400 where !(shown.navCoalescer.isIdle && shown.displayedItem != nil && shown.imageViewForTesting.showsPhotoNotStandIn) { try await Task.sleep(for: .milliseconds(5)) }
                guard let image = shown.imageViewForTesting.image, shown.displayedItem != nil, shown.imageViewForTesting.showsPhotoNotStandIn else { what = "viewer shows nothing"; break }
                allowed = [max(image.width, image.height) - 100]
                viewerMine.formUnion(allowed)
                if let url = shown.displayedItem?.group.primary, let id = allowed.first, at(url) == id, !copied.contains(id), !viewerRefusedOnce.contains(id) { must = [(id, url.path)] }
                // Under an error card is still the picture of the photo before. ⌫ is about the file of that name, whatever it is; a turn does nothing.
                if shown.contentRootForTesting.isShowingDecodeError { allowed = Set([shown.displayedItem.flatMap { at($0.group.primary) }].compactMap { $0 }); must = [] }
                turns = Bool.random(using: &dice)
                what = "viewer \(turns ? "turns" : "deletes") \(allowed)"
                shown.dispatch(turns ? .rotateRight : .deleteToTrash)
                await shown.waitForOrientationWrites(); await shown.waitForPendingTrash()
                if must.isEmpty, Bool.random(using: &dice) { allowed = viewerMine; shown.performUndo(); await shown.waitForOrientationWrites(); await shown.waitForPendingTrash() }
            default:
                what = "list again"
                browser.reloadCurrentFolder()
            }
            for window in windows { await finish(window.browser) }
            counts[String(what.prefix { $0 != " " }), default: 0] += 1

            let after = files(live)
            copied.formUnion(Dictionary(grouping: after, by: \.id).filter { $0.value.count > 1 }.keys)
            let now = Dictionary(grouping: after, by: \.id).mapValues { Set($0.map { $0.path + "#\(Self.sum($0.bytes))" }) }
            let old = Dictionary(grouping: before, by: \.id).mapValues { Set($0.map { $0.path + "#\(Self.sum($0.bytes))" }) }
            let changed = Set(old.keys.filter { now[$0] != old[$0] })
            for id in Set(now.keys).union(old.keys) where now[id] != old[id] {
                func names(_ all: Set<String>?) -> String { (all ?? []).map { String($0.suffix(28)) }.sorted().joined(separator: ",") }
                story[id, default: []].append("\(step) by \(windows.firstIndex { $0 === window }!) \(what): \(names(old[id])) -> \(names(now[id]))")
            }
            func fail(_ text: String, of ids: Set<Int> = []) {
                failures += 1
                for id in ids { print("SAID story of \(id):\n" + (story[id] ?? []).suffix(7).map { "SAID    " + $0 }.joined(separator: "\n")) }
                XCTFail("seed \(seed) step \(step) by \(windows.firstIndex { $0 === window }!) listed at \(window.listedStep) \(what): \(text) | \(browser.toastHost.content?.message ?? "-")")
            }
            if !changed.subtracting(allowed).isEmpty { fail("touched \(changed.subtracting(allowed)), allowed \(allowed)", of: changed.subtracting(allowed)) }
            for id in old.keys where now[id] == nil { fail("photo \(id) is nowhere") }
            // The one known refusal too many: an Undo brings a photo back as "b 2.jpg", but it is not the last one that Shrike
            // took away from b.jpg. The windows that show the present b.jpg are refused once.
            for path in Set(after.map(\.path)).subtracting(before.map(\.path)) where path.hasSuffix(" 2.jpg") || path.hasSuffix(" 3.jpg") {
                let name = String(path.dropLast(6)) + ".jpg"
                guard what.hasPrefix("undo") || what.hasPrefix("redo"), let id = byPath[name]?.id, lastTaken[name] != after.first(where: { $0.path == path })?.id else { continue }
                for other in windows { other.refusedOnce.insert(id) }
                viewerRefusedOnce.insert(id)
            }
            if what != "swap", what != "exchange" { for one in before where after.first(where: { $0.path == one.path })?.id != one.id { lastTaken[one.path] = one.id } }
            for path in Set(before.map(\.path)).union(after.map(\.path)) where !path.hasPrefix("F") && !path.hasPrefix("L") {
                let one = byPath[path], two = after.first { $0.path == path }
                if one != two { story2[path, default: []].append("\(step) by \(windows.firstIndex { $0 === window }!) \(what): \(one?.id ?? 0) -> \(two?.id ?? 0)") }
            }
            for (_, path) in must where !changed.contains(at(URL(fileURLWithPath: path)) ?? -1) {
                let name = path.split(separator: "/").suffix(2).joined(separator: "/")
                print("SAID story of \(name):\n" + (story2[name] ?? []).suffix(12).map { "SAID    " + $0 }.joined(separator: "\n"))
            }
            for (id, path) in must where !changed.contains(id) { refusals += 1; fail("the ordinary press on \(id) at \((path as NSString).lastPathComponent) was refused", of: [id]) }
            if step % 20 == 19 || step == steps - 1 {
                var all = Set(after.map(\.bytes))
                for path in (try? FileManager.default.subpathsOfDirectory(atPath: backups.path)) ?? [] {
                    if let bytes = try? Data(contentsOf: backups.appendingPathComponent(path)) { all.insert(bytes) }
                }
                for (id, bytes) in firstBytes where !all.contains(bytes) { fail("the original of \(id) is lost") }
            }
            for window in windows {
                let was = window.listedAt
                await settle(window)
                if window.listedAt > was { window.listedStep = step }
                let there = Set(window.browser.contentController.allItems.map(\.url))
                // A Rename and its Undo change the list without reading the folder.
                for url in there where window.listed[url] == nil { if let bytes = try? Data(contentsOf: url) { window.listed[url] = id(bytes) } }
                window.listed = window.listed.filter { there.contains($0.key) }
            }
            if step % 50 == 49 { FileHandle.standardError.write(Data("RANDOM seed \(seed) step \(step + 1), \(presses) presses\n".utf8)) }
            if failures > 5 { break }
        }
        print("RANDOM seed \(seed): \(steps) steps, \(presses) presses, \(refusals) ordinary ones refused (of \(checked) photos, \(excused) not checked), \(failures) faults, \(nextID) photos, \(counts.sorted { $0.key < $1.key }.map { "\($0.key) \($0.value)" }.joined(separator: ", "))")
    }
}

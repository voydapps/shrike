//
//  RandomShownPhotoTests.swift
//  ShrikeUITests
//
//  Keys, swipes, clicks in the strip and changes of the folder in any order, while
//  what is asked for (a photo, its stand-in) comes sooner or later. After every step:
//  the photo that is drawn is the one that is named; what a key does is done to it.
//  At the end of each round all is quiet, and picture, name, cursor and folder agree.
//  Some photos have a RAW beside them. A file is in one group only, and a RAW that was
//  listed as a photo of its own never gets into the group of another one.
//
//  SHOWN_SEEDS=1,2,3 SHOWN_ROUNDS=40 choose more than the short run.
//

import XCTest
import AppKit
@testable import ShrikeUI
@testable import ShrikeCore
@testable import ShrikeIO
@testable import ShrikeRendering

@MainActor
final class RandomShownPhotoTests: XCTestCase {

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

    /// What is at a name now, and every name a photo ever had.
    private struct Folder {
        var ever: [Int: Set<String>] = [:]
        var broken: Set<String> = []
        var renamed: [String: String] = [:]
        /// Another photo took a name in this round: until the window has read it again, its name stands beside the picture of the one before.
        var isMixed = false
        var nextWidth = 64, nextName = 0
        /// RAWs by how the list had them first: as a photo, or with one.
        var firstAlone: Set<String> = [], firstPaired: Set<String> = []
        /// The other half of a pair, which the same program renames a moment later.
        var half: (from: String, to: String)?
    }

    private var photos: WidthPhotos!
    private var known = Folder()
    private var dice = Dice(state: 0), pace = Dice(state: 0)

    override func setUp() async throws {
        MetalImageView.reduceMotionOverrideForTesting = false
    }
    override func tearDown() async throws {
        MetalImageView.reduceMotionOverrideForTesting = nil
        await WidthPhotos.pngsTake(0.005)
    }

    // MARK: Folder

    private func url(_ name: String) -> URL { photos.dir.appendingPathComponent(name) }
    private func names() -> [String] { ((try? FileManager.default.contentsOfDirectory(atPath: photos.dir.path)) ?? []).filter { !$0.hasPrefix(".") }.sorted() }
    private func newName(_ kind: String = "png") -> String {
        known.nextName += 1
        return String(format: "%02d-%d.%@", Int.random(in: 0..<60, using: &dice), known.nextName, kind)
    }
    private func photo(_ name: String) throws {
        known.nextWidth += 1
        try photos.photo(name, width: known.nextWidth)
        known.ever[known.nextWidth, default: []].insert(name)
    }
    private func width(_ url: URL) -> Int? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let p = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] else { return nil }
        return p[kCGImagePropertyPixelWidth] as? Int
    }
    /// "a.dng" for "a.png", and the other way round.
    private func partner(_ name: String) -> String { (name as NSString).deletingPathExtension + (name.hasSuffix(".dng") ? ".png" : ".dng") }

    /// A file in two groups, or a RAW in a group it was not in when it was listed first.
    private func groupFault(_ viewer: ViewerWindow) -> String? {
        let files = viewer.groups.flatMap { $0.allURLs.map(\.lastPathComponent) }
        if Set(files).count != files.count { return "a file twice: \(files.sorted())" }
        for group in viewer.groups {
            for (index, name) in group.allURLs.map(\.lastPathComponent).enumerated() where name.hasSuffix(".dng") {
                if index > 0, known.firstAlone.contains(name) { return "\(name) was a photo of its own, now it goes with \(group.primary.lastPathComponent)" }
                if index > 0 { known.firstPaired.insert(name) } else if !known.firstPaired.contains(name) { known.firstAlone.insert(name) }
            }
        }
        return nil
    }

    /// Photo → its names in the folder.
    private func table() -> [Int: Set<String>] {
        var all: [Int: Set<String>] = [:]
        for name in names() { all[width(url(name)) ?? 0, default: []].insert(name) }
        return all
    }
    private func move(_ a: String, _ b: String) throws {
        if !b.hasPrefix("."), !a.hasPrefix("."), let id = width(url(a)) { known.ever[id, default: []].insert(b) }
        if b.hasPrefix(".") == false, a.hasPrefix("."), let id = width(url(a)) { known.ever[id, default: []].insert(b) }
        if known.broken.contains(a) { known.broken.insert(b) }
        try FileManager.default.moveItem(at: url(a), to: url(b))
    }

    private func renamed(_ pairs: [(String, String)]) throws -> FolderChange {
        for (from, to) in pairs { try move(from, to); known.renamed[to] = from }
        return FolderChange(renamed: pairs.map { .init(from: url($0.0), to: url($0.1)) })
    }

    /// One change on the disk, and the report of it.
    private func change() throws -> (FolderChange, String) {
        let all = names().filter { $0.hasSuffix(".png") }, some = all.shuffled(using: &dice)
        if let (from, to) = known.half {
            known.half = nil
            if names().contains(from), !names().contains(to) { return (try renamed([(from, to)]), "ren other half \(from) \(to)") }
        }
        switch all.count < 4 ? 5 : Int.random(in: 0..<16, using: &dice) {
        case 0:
            known.isMixed = true
            try move(some[0], ".x"); try move(some[1], some[0]); try move(".x", some[1])
            return (FolderChange(modified: [url(some[0]), url(some[1])]), "swap \(some[0]) \(some[1])")
        case 1, 2:
            let to = newName()
            try move(some[0], to); known.renamed[to] = some[0]
            return (FolderChange(renamed: [.init(from: url(some[0]), to: url(to))]), "ren \(some[0]) \(to)")
        case 3, 4:
            try FileManager.default.removeItem(at: url(some[0]))
            return (FolderChange(removed: [url(some[0])]), "del \(some[0])")
        case 5, 6, 7:
            let name = newName()
            if Int.random(in: 0..<6, using: &dice) == 0 { try photos.broken(name); known.broken.insert(name) } else { try photo(name) }
            return (FolderChange(added: [url(name)]), "add \(name)")
        case 8, 9, 10:
            // A RAW alone, a RAW to a photo, or a photo to a RAW that is alone.
            let raws = names().filter { $0.hasSuffix(".dng") && !all.contains(partner($0)) }, bare = some.filter { !names().contains(partner($0)) }
            let kind = Int.random(in: 0..<3, using: &dice)
            let name = (kind == 0 ? raws.first : kind == 1 ? bare.first : nil).map(partner) ?? newName("dng")
            // Another file than the one that had this name before.
            known.firstAlone.remove(name); known.firstPaired.remove(name)
            try photo(name)
            return (FolderChange(added: [url(name)]), "add \(name)")
        case 11...14:
            // Another program renames a pair: both at once, one half only, or one half after the other.
            guard let photo = some.first(where: { names().contains(partner($0)) }) else { fallthrough }
            let new = newName(), both = [(photo, new), (partner(photo), partner(new))].shuffled(using: &dice), kind = Int.random(in: 0..<4, using: &dice)
            if kind == 0 { return (try renamed(both), "ren pair \(photo) \(new)") }
            if kind == 1 { known.half = both[1] }
            return (try renamed([both[0]]), "ren half \(both[0].0) \(both[0].1)")
        default:
            known.isMixed = true
            try photo(".new.png")
            known.ever[known.nextWidth] = [some[0]]
            _ = try FileManager.default.replaceItemAt(url(some[0]), withItemAt: url(".new.png"))
            return (FolderChange(modified: [url(some[0])]), "save \(some[0])")
        }
    }

    // MARK: Viewer

    private func drawn(_ viewer: ViewerWindow) -> Int? { viewer.imageViewForTesting.currentDisplayForTesting?.texture.width }

    /// Why picture and name don't agree; nil when they do.
    private func fault(_ viewer: ViewerWindow) -> String? {
        guard !known.isMixed, let item = viewer.displayedItem else { return nil }
        let name = item.shownURL.lastPathComponent
        if viewer.contentRootForTesting.isShowingDecodeError { // (Of a file that was gone, and has a new name since.)
            var old = name
            while known.broken.contains(old) == false, width(url(old)) != nil, let before = known.renamed[old] { old = before }
            return known.broken.contains(old) || width(url(old)) == nil ? nil : "the card of a broken photo, name \(name)" }
        guard let id = drawn(viewer) else { return nil }
        return known.ever[id]?.contains(name) == true ? nil : "drawn \(id) \(known.ever[id] ?? []), name \(name)"
    }

    private func quiet(_ viewer: ViewerWindow) async -> Bool {
        let deadline = Date().addingTimeInterval(30)   // only a net
        var still = 0
        while still < 3 {
            let idle = viewer.navCoalescer.isIdle && !viewer.isSettling && viewer.reportsInWorkForTesting == 0 && viewer.scansForTesting == 0
            still = idle ? still + 1 : 0
            if Date() > deadline { return false }
            try? await Task.sleep(for: .milliseconds(2))    // on purpose: three looks in a row
        }
        return true
    }

    private func later(_ most: Int) async {
        for _ in 0..<Int.random(in: 0...most, using: &pace) { await Task.yield() }
        if Int.random(in: 0..<4, using: &pace) == 0 { try? await Task.sleep(for: .milliseconds(Int.random(in: 1...20, using: &pace))) }   // on purpose: a slow disk
    }

    func testThePhotoOneSeesIsTheOneThatIsNamed() async throws {
        let environment = ProcessInfo.processInfo.environment
        let seeds = (environment["SHOWN_SEEDS"] ?? "1,2,3").split(separator: ",").compactMap { UInt64($0) }
        let rounds = Int(environment["SHOWN_ROUNDS"] ?? "") ?? 10
        var wrong: [String] = [], tally: [String: Int] = [:]
        for seed in seeds {
            try await run(seed, rounds, &wrong, &tally)
            if wrong.count > 60 { break }
        }
        print("SHOWN \(tally.sorted { $0.key < $1.key }.map { "\($0.key) \($0.value)" }.joined(separator: ", ")); \(wrong.count) wrong")
        for one in wrong.sorted(by: { !$0.hasPrefix("end") && $1.hasPrefix("end") }).prefix(16) { XCTFail(one) }
    }

    private func run(_ seed: UInt64, _ rounds: Int, _ wrong: inout [String], _ tally: inout [String: Int]) async throws {
        dice = Dice(state: seed); pace = Dice(state: seed &+ 1000); known = Folder()
        photos = try WidthPhotos()
        defer { photos.end() }
        await WidthPhotos.pngsTake(seed.isMultiple(of: 2) ? 1 : 0.005)       // with stand-ins, or without
        for _ in 0..<7 { try photo(newName()) }
        Self.say("open")
        // One RAW was opened without the photo beside it, one photo has a RAW that the window does not know yet.
        let some = names(), hidden = [some[0], partner(some[1])]
        for name in some.prefix(2) { try photo(partner(name)) }
        try photo(newName("dng"))
        let viewer = await photos.open(names().filter { !hidden.contains($0) }.map(url), at: 2), view = viewer.imageViewForTesting, strip = viewer.contentRootForTesting.filmstripForTesting
        defer { viewer.close() }
        viewer.folderWatcher?.stop()     // the reports come from here
        viewer.transfers.slots = DestinationSlots(defaults: makeTestDefaults())
        viewer.transfers.conflictResponder = { _ in Self.say("asked"); return ConflictAnswer(.replace) }
        viewer.alertResponderForTesting = { _ in 1 }
        let isSlow = seed % 3 != 0
        viewer.beforePaintForTesting = { [weak self] step in
            guard isSlow, step != .photo else { return }   // (.photo: a held one would be drawn too late, which can't be)
            await self?.later(12)
        }
        Self.say("opened")
        for round in 0..<rounds {
            var waiting: [FolderChange] = [], story: [String] = [], failed = false
            @MainActor func look(_ after: String) {
                guard !failed, let fault = fault(viewer) ?? groupFault(viewer) else { return }
                failed = true
                wrong.append("\(after.split(separator: " ").first ?? "") | seed \(seed) round \(round): \(fault) after \(story.suffix(9))")
            }
            for _ in 0..<Int.random(in: 2...8, using: &dice) {
                let what = Int.random(in: 0..<30, using: &dice)
                Self.say("\(seed) \(round) \(what) \(story.last ?? "")")
                tally["steps", default: 0] += 1
                switch what {
                case 0...3: story.append("next"); viewer.dispatch(.nextImage)
                case 4, 5: story.append("prev"); viewer.dispatch(.prevImage)
                case 6: story.append("last"); viewer.dispatch(Bool.random(using: &dice) ? .lastImage : .firstImage)
                case 7...10:
                    guard !view.canvasIsEmptyBehindCard, drawn(viewer) != nil else { break }
                    let forward = Int.random(in: 0..<3, using: &dice) > 0
                    story.append("swipe\(forward ? ">" : "<")")
                    view.finishActiveSwipe()
                    look("finish")
                    let can = viewer.contentRootForTesting.canNavigate
                    view.beginSwipe(isDirectionInverted: true, hasNext: can?(true) ?? false, hasPrevious: can?(false) ?? false)
                    view.handleSwipe(amount: forward ? -0.2 : 0.2, phase: .changed, isComplete: false)
                    if Bool.random(using: &dice) { await later(20); look("swiping"); view.handleSwipe(amount: forward ? -0.6 : 0.6, phase: .ended, isComplete: false) }
                case 11...13:
                    guard view.isSwipeActiveForTesting else { break }
                    let forward = view.swipeDrawnRectsForTesting.current.midX < view.bounds.midX
                    story.append("slid\(forward ? ">" : "<")")
                    view.handleSwipe(amount: forward ? -1 : 1, phase: [], isComplete: true)
                    tally["slides", default: 0] += 1
                case 14:
                    // Not at once: the strip gets a new list a moment later (tested alone).
                    guard let index = strip.cellFileNamesForTesting.keys.sorted().randomElement(using: &dice), !view.isSwipeActiveForTesting || environmentAllowsClicksInASlide else { break }
                    story.append("click \(index)")
                    strip.onSelectGlobal?(index)
                case 15...17:
                    try await press(viewer, waiting.isEmpty, &story, &tally) { wrong.append("press | seed \(seed) round \(round): \($0)") }
                case 24, 25:
                    // → or ← held down, and Home or End in the same turn.
                    let forward = Bool.random(using: &dice), times = Int.random(in: 2...9, using: &dice)
                    story.append("held\(forward ? ">" : "<")\(times)")
                    for _ in 0..<times { viewer.dispatch(forward ? .nextImage : .prevImage); look("held") }
                    if Int.random(in: 0..<3, using: &dice) == 0 { story.append("end or home"); viewer.dispatch(forward ? .firstImage : .lastImage) }
                    tally["held", default: 0] += 1
                case 26...28:
                    guard viewer.undoManagerForTesting.canUndo else { break }
                    view.finishActiveSwipe()
                    let isRedo = viewer.undoManagerForTesting.canRedo && Int.random(in: 0..<3, using: &dice) == 0
                    let text = isRedo ? "redo \(viewer.undoManagerForTesting.redoActionName)" : "undo \(viewer.undoManagerForTesting.undoActionName)"
                    story.append(text)
                    let namesBefore = Set(names()), nameBefore = viewer.displayedItem?.shownURL.lastPathComponent
                    if isRedo { viewer.performRedo() } else { viewer.performUndo() }
                    await viewer.waitForPendingTrash(); await viewer.waitForPendingFileWork(); await CullingUndo.waitForPendingWrites()
                    for (id, all) in table() { if id == 0 { known.broken.formUnion(all) } else { known.ever[id, default: []].formUnion(all) } }
                    if let nameBefore, namesBefore.contains(nameBefore), !names().contains(nameBefore),
                       let new = Set(names()).subtracting(namesBefore).first { known.renamed[new] = nameBefore }
                    tally[text, default: 0] += 1
                default:
                    let (report, text) = try change()
                    waiting.append(report); story.append(text)
                    if text.hasPrefix("ren ") {
                        tally[text.split(separator: " ").prefix(2).filter { !$0.contains(".") }.joined(separator: " "), default: 0] += 1
                        // A look at the folder can be faster than the report, and find the new name.
                        if Bool.random(using: &dice) { story.append("seen first"); viewer.insertAddedFiles(in: photos.dir); _ = await quiet(viewer) }
                    }
                }
                look(story.last ?? "")
                if !waiting.isEmpty, Bool.random(using: &dice) { story.append("report"); viewer.handleFolderChange(waiting.removeFirst(), in: photos.dir); look("report") }
                for _ in 0..<Int.random(in: 0...15, using: &dice) { await Task.yield(); look("turn") }
                if Int.random(in: 0..<4, using: &dice) == 0 { try? await Task.sleep(for: .milliseconds(Int.random(in: 1...25, using: &dice))) }   // on purpose, as above
                look("sleep")
            }
            for report in waiting { story.append("report"); viewer.handleFolderChange(report, in: photos.dir); look("report") }
            Self.say("round \(round): " + story.joined(separator: ", "))
            view.finishActiveSwipe()
            look("finish")
            // Shrike's own Move and Delete are not reported: a photo on its way out must not be listed again by a look at the folder.
            _ = await quiet(viewer)
            let gone = viewer.groups.flatMap(\.allURLs).map(\.lastPathComponent).filter { !names().contains($0) }
            if !gone.isEmpty { wrong.append("end | seed \(seed) round \(round): \(gone) listed and not there after \(story)") }
            // Reports in order: a rename or a delete of Shrike's own is known already, a listing says the rest.
            viewer.handleFolderChange(FolderChange(added: names().map(url)), in: photos.dir)
            let begun = Date(), ended = await quiet(viewer)
            tally["slowest end ms"] = max(tally["slowest end ms"] ?? 0, Int(Date().timeIntervalSince(begun) * 1000))
            known.isMixed = false
            look("quiet")
            var faults: [String] = []
            if !ended { faults.append("no end") }
            let name = viewer.displayedItem?.shownURL.lastPathComponent ?? "-", listed = viewer.groups.flatMap(\.allURLs).map(\.lastPathComponent).sorted()
            let card = viewer.contentRootForTesting.isShowingDecodeError
            if !listed.isEmpty {
                if width(url(name)) == nil { if !card { faults.append("no card for \(name)") } }
                else if card { faults.append("a card over \(name), which can be read") }
                else if width(url(name)) != drawn(viewer) { faults.append("\(name) is \(width(url(name)) ?? 0), drawn \(drawn(viewer) ?? 0)") }
                if !card, !view.showsPhotoNotStandIn { faults.append("a stand-in or nothing") }
                if viewer.title != name { faults.append("title \(viewer.title)") }
                if viewer.intent.currentIndex != viewer.displayedItem?.listIndex { faults.append("cursor \(viewer.intent.currentIndex), shown \(viewer.displayedItem?.listIndex ?? -1)") }
                // It can still fade out, when the full picture could not be read.
                let isBadgeGone = await WidthPhotos.wait(3) { viewer.contentRootForTesting.emptyStateChromeHiddenForTesting.badge }
                if !isBadgeGone { faults.append("PREVIEW stays") }
                if view.isSwipeActiveForTesting { faults.append("a swipe") }
                if strip.dragItem(for: viewer.intent.currentIndex) == nil { faults.append("no drag from the strip") }
                if !card, !viewer.canBeginEditingDisplayedPhoto { faults.append("no edit, picture of \((view.sourceID ?? "-").split(separator: "/").last ?? ""), shown \(name), list \(viewer.list.generation) item \(viewer.displayedItem?.generation ?? 0), idle \(viewer.navCoalescer.isIdle), same \(viewer.displayedItem.map { viewer.list[$0.listIndex] == $0.group } ?? false)") }
            }
            if listed != names() { faults.append("list \(listed), folder \(names())") }
            if !faults.isEmpty { wrong.append("end | seed \(seed) round \(round): \(faults.joined(separator: ", ")) after \(story)") }
            tally["rounds", default: 0] += 1
            while names().filter({ $0.hasSuffix(".png") }).count < 5 { try photo(newName()) }
            viewer.handleFolderChange(FolderChange(added: names().map(url)), in: photos.dir)
            _ = await quiet(viewer)
        }
    }
    /// Where it was, when it hangs.
    private static func say(_ text: String) {
        guard let path = ProcessInfo.processInfo.environment["SHOWN_TALKS"], let file = fopen(path, "a") else { return }
        fputs(text + "\n", file); fclose(file)
    }
    private let environmentAllowsClicksInASlide = ProcessInfo.processInfo.environment["SHOWN_CLICKS"] == "1"

    /// ⌫, stars, Rename or Move, while other things go on: to the photo one sees, or nothing.
    private func press(_ viewer: ViewerWindow, _ isReported: Bool, _ story: inout [String], _ tally: inout [String: Int], _ wrong: (String) -> Void) async throws {
        // A key ends a slide first: what is seen then is what it is for.
        viewer.imageViewForTesting.finishActiveSwipe()
        let before = table(), seen = drawn(viewer), item = viewer.displayedItem, card = viewer.contentRootForTesting.isShowingDecodeError
        let isReported = isReported && !viewer.isSettling
        let isFull = viewer.imageViewForTesting.showsPhotoNotStandIn && !card
        let isListed = item.map { viewer.list.index(of: $0.group.primary) != nil } ?? false
        // The files that go with it, as the window has told all along (`groupFault`).
        let others = Set((item?.group.allURLs ?? []).filter { $0 != item?.shownURL && FileManager.default.fileExists(atPath: $0.path) }.map { width($0) ?? 0 })
        let kind = Int.random(in: 0..<4, using: &dice), text = ["delete", "rate", "rename", "move"][kind]
        story.append("\(text) \(card ? "card" : "\(seen ?? 0)") as \(item?.shownURL.lastPathComponent ?? "-")")
        var changed: Set<Int> = []
        if kind == 1 {
            let all = names().map(url), stars = Int.random(in: 1...5, using: &dice)
            let old = await photos.services.metadataStore.records(for: all)
            guard viewer.displayedItem == item, drawn(viewer) == seen else { return }
            viewer.dispatch(.rate(stars))
            await CullingUndo.waitForPendingWrites()
            let new = await photos.services.metadataStore.records(for: all)
            changed = Set(all.filter { new[$0]?.rating != old[$0]?.rating }.compactMap { width($0) ?? 0 })
            if old[item?.group.primary ?? photos.dir]?.rating == stars { return }
        } else {
            let to = photos.root.appendingPathComponent("Target", isDirectory: true)
            try? FileManager.default.createDirectory(at: to, withIntermediateDirectories: true)
            let new = newName()
            viewer.renameResponderForTesting = { _ in (new as NSString).deletingPathExtension }
            if kind == 2, let now = item.flatMap({ width($0.shownURL) }) { known.ever[now, default: []].insert(new); known.renamed[new] = item?.shownURL.lastPathComponent }
            if kind == 2 {
                known.renamed[partner(new)] = item?.shownURL.lastPathComponent
                for id in others.union([item.flatMap { width($0.shownURL) } ?? 0]) where id != 0 { known.ever[id, default: []].formUnion([new, partner(new)]) }
            }
            if card, kind == 2 { known.broken.formUnion([new, partner(new)]) }
            switch kind {
            case 0: viewer.dispatch(.deleteToTrash)
            case 2: viewer.dispatch(.rename)
            default: viewer.transfers.slots.setLast(to, for: .move); viewer.fileToFolder(.move, .last)
            }
            for _ in 0..<4 { await Task.yield() }
            Self.say(story.suffix(12).joined(separator: ", "))
            await viewer.waitForPendingTrash(); await viewer.waitForPendingFileWork()
            Self.say("done")
            let after = table()
            changed = Set(Set(before.keys).union(after.keys).filter { before[$0] != after[$0] })
        }
        tally["keys", default: 0] += 1
        if changed.isEmpty { tally[isFull ? (isReported ? (isListed ? "refused" : "refused, not listed") : "refused, unreported") : "refused, no photo", default: 0] += 1; return }
        let right = others.union([card ? 0 : seen ?? -1])
        guard changed != right else { return }
        // Of a stand-in or an empty canvas nothing is known but the name; stars and Rename go by the name, too.
        if !isReported || !isFull { tally[isFull ? "by name, unreported" : "by name, no photo", default: 0] += 1; if kind != 0 || !isFull { return } }
        wrong("\(text) changed \(changed), seen \(card ? "a card" : "\(seen ?? 0)") as \(item?.shownURL.lastPathComponent ?? "-"), full \(isFull), reported \(isReported) after \(story.suffix(8))")
    }
}

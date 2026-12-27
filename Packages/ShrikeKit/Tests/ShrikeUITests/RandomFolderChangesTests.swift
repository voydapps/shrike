//
//  RandomFolderChangesTests.swift
//  ShrikeUITests
//
//  Photos are renamed, swapped, saved over, added and deleted behind the
//  viewer's back while the user moves on and turns photos. Whatever the order:
//  no key ever changes a photo that is not on the screen, and once everything
//  is quiet the window's name, its picture and the file at that name agree.
//  Fixed seeds; the reports have the shapes the folder watcher gives them.
//

import XCTest
import AppKit
import ImageIO
@testable import ShrikeUI
@testable import ShrikeCore
@testable import ShrikeEdit
@testable import ShrikeIO
@testable import ShrikeRendering

@MainActor
final class RandomFolderChangesTests: XCTestCase {

    private var root: URL!
    private var dir: URL!
    private var store: BackupStore!
    private var nextSize = 0
    private var longEdge = 0

    override func setUp() async throws {
        root = TestScratch.directory.appendingPathComponent("random-\(UUID().uuidString)", isDirectory: true)
        ViewerWindow.orientationWriteDelay = .seconds(120)   // written when the test says so
        longEdge = Prefs.maxDisplayLongEdge
    }

    override func tearDown() async throws {
        ViewerWindow.orientationWriteDelay = .milliseconds(500)
        Prefs.maxDisplayLongEdge = longEdge
        try? FileManager.default.removeItem(at: root)
    }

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

    /// The long edge and the colour say which photo it is, also after a turn.
    private func photo(_ name: String) throws {
        nextSize += 1
        XCTAssertLessThan(nextSize, 7 * 7 * 7, "each photo has a colour of its own")
        let url = dir.appendingPathComponent(name)
        let context = CGContext(data: nil, width: 1000 + nextSize, height: 300, bitsPerComponent: 8, bytesPerRow: 0,
                                space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        let parts = [nextSize / 49, nextSize / 7 % 7, nextSize % 7].map { CGFloat(20 + 36 * $0) / 255 }
        context.setFillColor(CGColor(srgbRed: parts[0], green: parts[1], blue: parts[2], alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 1000 + nextSize, height: 300))
        let to = CGImageDestinationCreateWithURL(url as CFURL, "public.jpeg" as CFString, 1, nil)!
        CGImageDestinationAddImage(to, context.makeImage()!, nil)
        XCTAssertTrue(CGImageDestinationFinalize(to))
    }

    private func names() -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []).filter { !$0.hasPrefix(".") }.sorted()
    }

    /// Which photo is at the name, and how it is turned.
    private func file(_ name: String) -> (photo: Int, turn: Int)? {
        guard let source = CGImageSourceCreateWithURL(dir.appendingPathComponent(name) as CFURL, nil),
              let p = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let w = p[kCGImagePropertyPixelWidth] as? Int, let h = p[kCGImagePropertyPixelHeight] as? Int else { return nil }
        return (max(w, h), p[kCGImagePropertyOrientation] as? Int ?? 1)
    }
    private func turns() -> [Int: Int] {
        Dictionary(names().compactMap { file($0) }.map { ($0.photo, $0.turn) }, uniquingKeysWith: { a, _ in a })
    }
    /// Which photo is on the canvas, by the colour of its texture. Not by its size: a small
    /// screen gets a smaller picture, and then all turned photos have the same long edge.
    private func painted(_ viewer: ViewerWindow) -> Int {
        guard viewer.imageViewForTesting.image != nil, let colour = viewer.imageViewForTesting.lastUploadedBytesForTesting else { return 0 }
        let parts = [colour.x, colour.y, colour.z].map { (Int($0) - 20 + 18) / 36 }
        return 1000 + parts[0] * 49 + parts[1] * 7 + parts[2]
    }

    private func quiet(_ viewer: ViewerWindow) async -> Bool {
        let deadline = Date().addingTimeInterval(20)   // only a net
        var still = 0
        while still < 3 {
            let idle = viewer.navCoalescer.isIdle && !viewer.isSettling && viewer.reportsInWorkForTesting == 0 && viewer.scansForTesting == 0
            still = idle ? still + 1 : 0
            if Date() > deadline { return false }
            try? await Task.sleep(for: .milliseconds(2))
        }
        return true
    }

    /// One change on the disk, and the report the watcher makes of it.
    private func change(_ dice: inout Dice) throws -> FolderChange {
        func url(_ name: String) -> URL { dir.appendingPathComponent(name) }
        func move(_ a: String, _ b: String) throws { try FileManager.default.moveItem(at: url(a), to: url(b)) }
        let all = names(), some = all.shuffled(using: &dice)
        let free = (1...40).map { String(format: "%02d.jpg", $0) }.filter { !all.contains($0) }.randomElement(using: &dice)!
        switch all.count < 4 ? 5 : Int.random(in: 0..<7, using: &dice) {
        case 0, 1:   // two names swap
            try move(some[0], ".x"); try move(some[1], some[0]); try move(".x", some[1])
            return FolderChange(modified: [url(some[1]), url(some[0])])
        case 2:      // every name moves on by one
            let at = Int.random(in: 0..<(all.count - 2), using: &dice)
            try move(all[at + 2], free); try move(all[at + 1], all[at + 2]); try move(all[at], all[at + 1])
            return FolderChange(added: [url(free)], removed: [url(all[at])], modified: [url(all[at + 1]), url(all[at + 2])])
        case 3:
            try move(some[0], free)
            return FolderChange(renamed: [.init(from: url(some[0]), to: url(free))])
        case 4:
            try FileManager.default.removeItem(at: url(some[0]))
            return FolderChange(removed: [url(some[0])])
        case 5:
            try photo(free)
            return FolderChange(added: [url(free)])
        default:     // another app saves over it
            try photo(".new.jpg")
            _ = try FileManager.default.replaceItemAt(url(some[0]), withItemAt: url(".new.jpg"))
            return FolderChange(modified: [url(some[0])])
        }
    }

    func testNameAndPictureAgree() async throws {
        var steps = 0, turned = 0, refused = 0, small = 0, wrong: [String] = []
        for seed in UInt64(1)...6 {
            var dice = Dice(state: seed)
            // Every second time as on a small screen: smaller pictures than the photos.
            Prefs.maxDisplayLongEdge = seed.isMultiple(of: 2) ? 1024 : longEdge
            dir = root.appendingPathComponent("\(seed)/Photos", isDirectory: true)   // no folder beside it
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            for i in 1...8 { try photo(String(format: "%02d.jpg", i * 4)) }
            store = BackupStore(root: root.appendingPathComponent("Backups \(seed)"))
            var services = ShrikeServices.makeDefault()
            services.backupStore = store
            let viewer = ViewerWindow(groups: names().map { ImageGroup(primary: dir.appendingPathComponent($0)) }, startIndex: 3, services: services)
            defer { viewer.close() }
            _ = await quiet(viewer)
            viewer.folderWatcher?.stop()   // the reports come from here
            for round in 0..<Self.rounds {
                var waiting: [FolderChange] = [], story: [String] = []
                for _ in 0..<Int.random(in: 1...6, using: &dice) {
                    steps += 1
                    switch Int.random(in: 0..<10, using: &dice) {
                    case 0...2: viewer.dispatch(.nextImage); story.append("next")
                    case 3, 4: viewer.dispatch(.prevImage); story.append("prev")
                    case 5:
                        let before = turns(), seen = painted(viewer)
                        viewer.dispatch(.rotateRight)
                        await viewer.waitForOrientationWrites()
                        let after = turns(), changed = after.filter { before[$0.key] != nil && before[$0.key] != $0.value }.map(\.key)
                        if changed.isEmpty { refused += 1 } else { turned += 1 }
                        story.append("turn \(seen)")
                        if changed.contains(where: { $0 != seen }) { wrong.append("seed \(seed) round \(round): \(seen) shown, \(changed) turned after \(story)") }
                    default:
                        let report = try change(&dice)
                        waiting.append(report)
                        story.append(Self.text(report))
                    }
                    if !waiting.isEmpty, Bool.random(using: &dice) { viewer.handleFolderChange(waiting.removeFirst(), in: dir) }
                    for _ in 0..<Int.random(in: 0...12, using: &dice) { await Task.yield() }
                    // On purpose: a decode or a report gets a turn at different places.
                    if Int.random(in: 0..<4, using: &dice) == 0 { try? await Task.sleep(for: .milliseconds(Int.random(in: 1...25, using: &dice))) }
                }
                for report in waiting { viewer.handleFolderChange(report, in: dir) }
                let ended = await quiet(viewer)
                let name = viewer.displayedItem?.shownURL.lastPathComponent ?? "-"
                let listed = viewer.groups.map(\.primary.lastPathComponent).sorted()
                var faults: [String] = []
                if !ended { faults.append("no end") }
                if file(name)?.photo != painted(viewer) { faults.append("\(name) is \(file(name)?.photo ?? 0), picture \(painted(viewer))") }
                if let image = viewer.imageViewForTesting.image, painted(viewer) > max(image.width, image.height) { small += 1 }
                if viewer.title != name { faults.append("title \(viewer.title)") }
                if listed != names() { faults.append("list \(listed), folder \(names())") }
                if !viewer.imageViewForTesting.showsPhotoNotStandIn { faults.append("small picture") }
                if viewer.intent.currentIndex != viewer.displayedItem?.listIndex { faults.append("cursor") }
                if !faults.isEmpty { wrong.append("seed \(seed) round \(round): \(faults.joined(separator: ", ")) after \(story)") }
            }
        }
        print("PROBE \(steps) steps, \(turned) turned, \(refused) refused, \(small) smaller pictures, \(wrong.count) wrong")
        XCTAssertGreaterThan(turned, 10)
        XCTAssertGreaterThan(small, 0, "some pictures are smaller than their photos")
        for one in wrong.prefix(12) { XCTFail(one) }
    }
    private static func text(_ report: FolderChange) -> String {
        func names(_ sign: String, _ urls: [URL]) -> String { urls.map { " " + sign + $0.deletingPathExtension().lastPathComponent }.joined() }
        return names("+", report.added) + names("-", report.removed) + names("~", report.modified) + report.renamed.map { names("", [$0.from]) + ">" + $0.to.deletingPathExtension().lastPathComponent }.joined()
    }
    private static let rounds = 60
}

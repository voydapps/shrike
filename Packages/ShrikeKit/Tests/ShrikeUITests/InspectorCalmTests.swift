//
//  InspectorCalmTests.swift
//  ShrikeUITests
//
//  The viewer's Info panel does not shrink and grow at a photo change: the
//  old rows stay until the new ones are read; after `staleLimit` the values
//  that are not known go blank and the rows keep their place.
//

import AppKit
import Combine
import ImageIO
import UniformTypeIdentifiers
import XCTest
@testable import ShrikeUI
@testable import ShrikeCore

/// A held header read: waits until `open`.
actor ReadGate {
    private var isOpen = false
    private var waiting: [CheckedContinuation<Void, Never>] = []
    func wait() async {
        if isOpen { return }
        await withCheckedContinuation { waiting.append($0) }
    }
    func open() {
        isOpen = true
        waiting.forEach { $0.resume() }
        waiting = []
    }
}

@MainActor
final class InspectorCalmTests: XCTestCase {

    private var dir: URL!

    override func setUp() async throws {
        dir = TestScratch.directory.appendingPathComponent("shrike-calm-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: dir)
    }

    private func jpeg(_ name: String, width: Int = 240, height: Int = 160, camera: String? = "One") throws -> URL {
        let url = dir.appendingPathComponent(name)
        let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpace(name: CGColorSpace.sRGB)!,
                            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil)!
        var properties: [CFString: Any] = [:]
        if let camera {
            properties[kCGImagePropertyTIFFDictionary] = [kCGImagePropertyTIFFModel: camera]
            properties[kCGImagePropertyExifDictionary] = [kCGImagePropertyExifFNumber: 2.8,
                                                          kCGImagePropertyExifISOSpeedRatings: [200]]
            properties[kCGImagePropertyGPSDictionary] = [
                kCGImagePropertyGPSLatitude: 45.4, kCGImagePropertyGPSLatitudeRef: "N",
                kCGImagePropertyGPSLongitude: 12.3, kCGImagePropertyGPSLongitudeRef: "E"]
        }
        CGImageDestinationAddImage(dest, ctx.makeImage()!, properties as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(dest))
        return url
    }

    private func waitUntil(_ condition: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(5)
        while !condition(), Date() < deadline { try? await Task.sleep(for: .milliseconds(5)) }
        return condition()
    }

    /// A panel that has shown `url` and read it.
    private func panel(showing url: URL) async -> InspectorPanel {
        let panel = InspectorPanel()
        panel.headerReadsEnabled = true
        panel.updateForURL(url)
        await panel.waitForInfo()
        return panel
    }

    private func value(_ facts: InspectorFacts, _ label: String) -> String? {
        (facts.file + facts.capture).first { $0.label == label }.map { $0.hidden ? " " : $0.value }
    }

    private func labels(_ facts: InspectorFacts) -> [String] { (facts.file + facts.capture).map(\.label) }

    private func gate(_ panel: InspectorPanel) -> ReadGate {
        let gate = ReadGate()
        panel.readGateForTesting = { _ in await gate.wait() }
        return gate
    }

    func testAPhotoChangeShowsTheNewNameAtOnceAndChangesTheRowsOnce() async throws {
        let a = try jpeg("a.jpg"), b = try jpeg("b.jpg", width: 64, height: 48, camera: "Two")
        let panel = await panel(showing: a)
        panel.staleLimit = .seconds(60)
        let model = panel.modelForTesting
        let old = model.facts
        var published: [InspectorFacts] = []
        let sink = model.$facts.dropFirst().sink { published.append($0) }
        panel.updateForURL(b)
        XCTAssertEqual(model.url, b)
        XCTAssertEqual(model.facts, old, "the rows stay until the new ones are read")
        await panel.waitForInfo()
        XCTAssertEqual(published.count, 1, "\(published.map(labels))")
        XCTAssertEqual(value(model.facts, "Camera"), "Two")
        XCTAssertEqual(value(model.facts, "Dimensions"), "64 × 48")
        sink.cancel()
    }

    func testASlowReadBlanksTheValuesAndKeepsTheHeight() async throws {
        let a = try jpeg("a.jpg"), b = try jpeg("b.jpg", width: 64, height: 48, camera: nil)
        let panel = await panel(showing: a)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 320, height: 900),
                              styleMask: [.titled], backing: .buffered, defer: true)
        window.contentView = panel
        func height() async -> CGFloat {
            panel.contentViewForTesting.layoutSubtreeIfNeeded()
            panel.layoutSubtreeIfNeeded()
            for _ in 0..<50 { await Task.yield() }
            return panel.modelForTesting.contentHeight
        }
        let model = panel.modelForTesting
        panel.updateOriginalDate(Date(timeIntervalSince1970: 1_700_000_000))
        let before = await height()
        let old = model.facts
        XCTAssertNotNil(old.location)
        panel.setListingFacts([b: InspectorFileInput(type: .jpeg, fileSize: 1234)])
        let gate = gate(panel)
        panel.staleLimit = .milliseconds(20)
        panel.updateForURL(b)
        let blanked = await waitUntil { model.facts != old }
        XCTAssertTrue(blanked, "old values do not stand under the new name")
        XCTAssertEqual(labels(model.facts), labels(old), "every row keeps its place")
        XCTAssertEqual(value(model.facts, "Size"), FileSizeText.string(1234), "the listing's value is filled in")
        XCTAssertEqual(value(model.facts, "Camera"), " ")
        XCTAssertEqual(value(model.facts, "Dimensions"), " ")
        XCTAssertEqual(model.facts.location, old.location, "kept for its room, drawn unseen")
        XCTAssertNil(model.facts.coordinate)
        XCTAssertTrue(model.originalStale)
        XCTAssertFalse(model.originalAvailable)
        let during = await height()
        XCTAssertGreaterThan(before, 0)
        XCTAssertEqual(before, during, accuracy: 0.5, "the column holds its height")
        await gate.open()
        await panel.waitForInfo()
        XCTAssertEqual(value(model.facts, "Dimensions"), "64 × 48")
        XCTAssertEqual(model.facts.capture, [], "no camera data: the true rows")
        XCTAssertNil(model.facts.location)
    }

    /// A held arrow key on a slow disk: the limit is not started again by
    /// every photo, and only the last photo's read is shown.
    func testAHeldKeyBlanksInTimeAndTheNewestPhotoWins() async throws {
        let a = try jpeg("a.jpg"), b = try jpeg("b.jpg", camera: "Two"), c = try jpeg("c.jpg", camera: "Three")
        let panel = await panel(showing: a)
        let model = panel.modelForTesting
        let gate = gate(panel)
        panel.staleLimit = .milliseconds(150)
        var presses = 0
        while value(model.facts, "Camera") != " ", presses < 100 {
            panel.updateForURL(presses % 2 == 0 ? b : c)
            presses += 1
            try await Task.sleep(for: .milliseconds(30))
        }
        XCTAssertLessThan(presses, 100, "the old values never went blank")
        let blank = model.facts
        var published: [InspectorFacts] = []
        let sink = model.$facts.dropFirst().sink { published.append($0) }
        panel.updateForURL(b)
        panel.updateForURL(c)
        XCTAssertEqual(labels(model.facts), labels(blank))
        XCTAssertEqual(value(model.facts, "Camera"), " ", "stays blank, never the old values")
        published = []
        await gate.open()
        await panel.waitForInfo()
        for _ in 0..<50 { await Task.yield() }
        XCTAssertEqual(published.count, 1, "only the newest read is shown")
        XCTAssertEqual(value(model.facts, "Camera"), "Three")
        sink.cancel()
    }

    func testAListingThatArrivesWhileOldRowsStandDoesNotShrinkThem() async throws {
        let a = try jpeg("a.jpg"), b = try jpeg("b.jpg")
        let panel = await panel(showing: a)
        let old = panel.modelForTesting.facts
        let gate = gate(panel)
        panel.staleLimit = .seconds(60)
        panel.updateForURL(b)
        panel.setListingFacts([b: InspectorFileInput(type: .jpeg, fileSize: 1234)])
        XCTAssertEqual(panel.modelForTesting.facts, old)
        await gate.open()
        await panel.waitForInfo()
    }

    func testAnEarlyEditsAnswerChangesTogetherWithTheRows() async throws {
        let a = try jpeg("a.jpg"), b = try jpeg("b.jpg")
        let panel = await panel(showing: a)
        let model = panel.modelForTesting
        panel.updateOriginalDate(Date(timeIntervalSince1970: 1_700_000_000))
        let gate = gate(panel)
        panel.staleLimit = .seconds(60)
        panel.updateForURL(b)
        XCTAssertNotNil(model.originalKeptSince, "the Edits section keeps its place")
        panel.updateOriginalDate(nil, backupExpected: false)
        XCTAssertNotNil(model.originalKeptSince, "waits for the rows")
        await gate.open()
        await panel.waitForInfo()
        XCTAssertNil(model.originalKeptSince)
        XCTAssertFalse(model.originalAvailable)
    }

    /// The backup lookup may take longer than the header read.
    func testALateEditsAnswerDoesNotLeaveTheOldLineStanding() async throws {
        let a = try jpeg("a.jpg"), b = try jpeg("b.jpg")
        let panel = await panel(showing: a)
        let model = panel.modelForTesting
        panel.updateOriginalDate(Date(timeIntervalSince1970: 1_700_000_000))
        panel.staleLimit = .milliseconds(20)
        panel.updateForURL(b)
        await panel.waitForInfo()
        let blanked = await waitUntil { model.originalStale }
        XCTAssertTrue(blanked)
        XCTAssertFalse(model.originalAvailable)
        panel.updateOriginalDate(nil, backupExpected: false)
        XCTAssertNil(model.originalKeptSince)
    }
}

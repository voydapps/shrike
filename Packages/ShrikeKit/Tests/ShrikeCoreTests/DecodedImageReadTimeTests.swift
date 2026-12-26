//
//  DecodedImageReadTimeTests.swift
//  ShrikeCoreTests
//
//  A picture says when its file was read, not when somebody asked for it: a
//  decode can wait for its turn, and the file can be another one by then.
//

import XCTest
import CoreGraphics
import ImageIO
@testable import ShrikeCore

final class DecodedImageReadTimeTests: XCTestCase {

    private var url: URL!

    override func setUpWithError() throws {
        let dir = TestScratch.directory.appendingPathComponent("read-time-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        url = dir.appendingPathComponent("a.jpg")
        let ctx = CGContext(data: nil, width: 60, height: 40, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        let to = CGImageDestinationCreateWithURL(url as CFURL, "public.jpeg" as CFString, 1, nil)!
        CGImageDestinationAddImage(to, ctx.makeImage()!, nil)
        XCTAssertTrue(CGImageDestinationFinalize(to))
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }

    /// Holds the only slot of `lane` until the returned closure is called.
    private func occupy(_ lane: DecodeLane) async -> () -> Void {
        let release = DispatchSemaphore(value: 0)
        await withCheckedContinuation { (taken: CheckedContinuation<Void, Never>) in
            Task { try? await lane.run { taken.resume(); release.wait() } }
        }
        return { release.signal() }
    }

    func testADecodeThatWaitedForItsTurn() async throws {
        let lane = DecodeLane(width: 1), free = await occupy(lane)
        let queue = DecodeQueue(lane: lane)
        await queue.setNavigation(list: [FileImageSource(url: url)], currentIndex: 0)
        let asked = Task { try await queue.jumpToEntry(index: 0) }
        try await Task.sleep(for: .milliseconds(150))   // on purpose: it waits behind the other work
        let freed = ReadMoment.now
        free()
        let entry = try await asked.value
        XCTAssertGreaterThanOrEqual(entry.readAt.moment, freed)
        XCTAssertLessThan(entry.readAt.moment, .now)
        // The same picture from the cache keeps its time.
        let again = try await queue.jumpToEntry(index: 0)
        XCTAssertEqual(again.readAt, entry.readAt)
    }

    func testTheEarlyDecodeOfALaunch() async throws {
        let lane = DecodeLane(width: 1), free = await occupy(lane), handoff = DecodeHandoff()
        handoff.start(url: url, targetLongEdge: 64, preparer: nil, lane: lane)
        try await Task.sleep(for: .milliseconds(150))   // on purpose: it waits behind the other work
        let freed = ReadMoment.now
        free()
        let task = try XCTUnwrap(handoff.claim(url: url, target: 64))
        let entry = try await task.value
        XCTAssertGreaterThanOrEqual(entry.readAt.moment, freed)
    }

    func testTheFullSize() async throws {
        let free = await occupy(.fullResolution)
        let queue = DecodeQueue()
        await queue.setNavigation(list: [FileImageSource(url: url)], currentIndex: 0)
        let asked = Task { try await queue.loadFullResolution(at: 0) }
        try await Task.sleep(for: .milliseconds(150))   // on purpose: it waits behind the other work
        let freed = ReadMoment.now
        free()
        let entry = try await asked.value
        XCTAssertGreaterThanOrEqual(entry.readAt.moment, freed)
    }
}

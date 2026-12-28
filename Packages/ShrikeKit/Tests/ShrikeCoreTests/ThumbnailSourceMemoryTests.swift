import XCTest
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
import os
@testable import ShrikeCore

/// The memory reserved for a thumbnail counts the whole photo for the formats
/// ImageIO has to decode in full, and only for those.
final class ThumbnailSourceMemoryTests: XCTestCase {
    private var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("srcmem-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: dir) }

    private func picture(_ name: String, _ type: UTType, side: Int = 1000, interlaced: Bool = false) throws -> URL {
        let url = dir.appendingPathComponent(name)
        let ctx = try XCTUnwrap(CGContext(data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        let dest = try XCTUnwrap(CGImageDestinationCreateWithURL(url as CFURL, type.identifier as CFString, 1, nil))
        let props: [CFString: Any] = interlaced
            ? [kCGImagePropertyPNGDictionary: [kCGImagePropertyPNGInterlaceType: 1]] : [:]
        CGImageDestinationAddImage(dest, try XCTUnwrap(ctx.makeImage()), props as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(dest))
        return url
    }

    /// Bytes reserved while the thumbnail of `url` is made.
    private func reserved(_ url: URL, budget: Int = 64 << 20) async throws -> Int {
        let resources = ImageResourceBudget(configuration: .init(normalBudget: budget, monitorSystemPressure: false))
        let cache = try ThumbnailCache(diskURL: dir.appendingPathComponent("thumbs-\(UUID().uuidString)"),
                                       resources: resources)
        let seen = OSAllocatedUnfairLock(initialState: 0)
        var hooks = ThumbnailCache.TestHooks()
        hooks.beforeDiskRead = { _ in seen.withLock { $0 = resources.snapshot().reservedEstimatedBytes } }
        await cache.setHooksForTesting(hooks)
        _ = try await cache.thumbnail(for: FileImageSource(url: url), maxPixelSize: 64)
        await cache.waitForPendingDiskWrites()
        return seen.withLock { $0 }
    }

    private var small: Int { get throws { try ImageWorkingSetEstimate(width: 64, height: 64).totalBytes } }

    func testFullDecodeFormatsReserveForTheWholePhoto() async throws {
        let gif = try await reserved(try picture("a.gif", .gif))
        XCTAssertEqual(gif, 8_000_000)
        let interlaced = try await reserved(try picture("i.png", .png, interlaced: true))
        XCTAssertEqual(interlaced, 4_000_000)
    }

    func testFormatsThatDecodeSmallReserveForTheThumbnailOnly() async throws {
        for (name, type) in [("a.jpg", UTType.jpeg), ("a.png", .png), ("a.tif", .tiff)] {
            let bytes = try await reserved(try picture(name, type))
            XCTAssertEqual(bytes, try small, name)
        }
    }

    /// A photo bigger than the budget still gets its thumbnail, and two such
    /// decodes at most fit at once.
    func testAHugePhotoIsCappedAtHalfTheBudget() async throws {
        let bytes = try await reserved(try picture("big.gif", .gif, side: 2000), budget: 8 << 20)
        XCTAssertEqual(bytes, 4 << 20)
    }

    // MARK: - A big photo must not hold up the others

    private func setup(held: Int, budget: Int = 64 << 20) throws
        -> (resources: ImageResourceBudget, cache: ThumbnailCache, lease: ImageResourceLease) {
        let resources = ImageResourceBudget(configuration: .init(normalBudget: budget, monitorSystemPressure: false))
        let photos = ImageResourceOwner()
        let lease = resources.retain([ImageResourceCost(identity: .init(object: NSObject(), kind: .cpuPixels), bytes: held)],
                                     owner: photos, category: .displayCache)
        let cache = try ThumbnailCache(diskURL: dir.appendingPathComponent("thumbs-\(UUID().uuidString)"), resources: resources)
        return (resources, cache, lease)
    }

    /// What the viewer asks for when it loads the next photo ahead.
    private func lookAheadFits(_ resources: ImageResourceBudget) -> Bool {
        resources.tryReserve(bytes: 4 << 20, owner: ImageResourceOwner(), category: .decodeWork,
                             priority: .speculative, policy: .bounded) != nil
    }

    func testAPrefetchThatDoesNotFitIsSkippedAndTheRestGoesOn() async throws {
        let (resources, cache, lease) = try setup(held: 40 << 20)
        defer { withExtendedLifetime(lease) {} }
        let gif = FileImageSource(url: try picture("big.gif", .gif, side: 2200))      // 38 MB, capped at 32
        let small = try (0..<5).map { FileImageSource(url: try picture("s\($0).jpg", .jpeg, side: 200)) }
        await cache.prefetch([gif] + small, maxPixelSize: 64)
        for source in small { _ = try await cache.thumbnail(for: source, maxPixelSize: 64, priority: .prefetch) }
        while await cache.hasJobForTesting(for: gif, maxPixelSize: 64) { await Task.yield() }
        XCTAssertEqual(resources.snapshot().pendingWaiterCount, 0)
        XCTAssertTrue(lookAheadFits(resources))
        // On screen it gets its turn, and leaves nothing behind.
        _ = try await cache.thumbnail(for: gif, maxPixelSize: 64, priority: .visible)
        XCTAssertTrue(lookAheadFits(resources))
    }

    /// A contact sheet waits for photos that are not on screen.
    func testABigPhotoSomeoneWaitsForIsMade() async throws {
        let (resources, cache, lease) = try setup(held: 60 << 20)
        defer { withExtendedLifetime(lease) {} }
        let gif = FileImageSource(url: try picture("big.gif", .gif, side: 2200))
        _ = try await cache.thumbnail(for: gif, maxPixelSize: 64, priority: .nearby)
        XCTAssertEqual(resources.snapshot().pendingWaiterCount, 0)
    }

    func testABigPhotoFitsWhenMemoryIsShort() async throws {
        for (pressure, held) in [(ImageMemoryPressure.warning, 1 << 20), (.critical, 0)] {
            let (resources, cache, lease) = try setup(held: held)
            defer { withExtendedLifetime(lease) {} }
            resources.setPressureForTesting(pressure)
            for priority in [ThumbnailPriority.nearby, .visible] {
                let gif = FileImageSource(url: try picture("\(pressure)-\(priority).gif", .gif, side: 2200))
                let jpeg = FileImageSource(url: try picture("\(pressure)-\(priority).jpg", .jpeg, side: 200))
                async let big = cache.thumbnail(for: gif, maxPixelSize: 64, priority: priority)
                async let little = cache.thumbnail(for: jpeg, maxPixelSize: 64, priority: .nearby)
                _ = try await (big, little)
            }
            XCTAssertEqual(resources.snapshot().pendingWaiterCount, 0)
        }
    }

    /// A big photo on screen waits for running work to end, but not in the
    /// queue, so the viewer can still load the next photo.
    func testABigPhotoOnScreenDoesNotStopTheLookAhead() async throws {
        let (resources, cache, lease) = try setup(held: 40 << 20)
        defer { withExtendedLifetime(lease) {} }
        let asked = expectation(description: "asked for memory")
        var hooks = ThumbnailCache.TestHooks()
        hooks.beforeResourceReservation = { asked.fulfill() }
        await cache.setHooksForTesting(hooks)
        let running = resources.tryReserve(bytes: 1 << 20, owner: ImageResourceOwner(), category: .decodeWork,
                                           priority: .visible, policy: .bounded)
        let gif = FileImageSource(url: try picture("big.gif", .gif, side: 2200))
        async let big = cache.thumbnail(for: gif, maxPixelSize: 64, priority: .visible)
        await fulfillment(of: [asked], timeout: TestWait.limit)
        for _ in 0..<100 {
            XCTAssertTrue(lookAheadFits(resources))
            await Task.yield()
        }
        let waiting = await cache.hasJobForTesting(for: gif, maxPixelSize: 64)
        XCTAssertTrue(waiting)
        running?.release()
        _ = try await big
        XCTAssertTrue(lookAheadFits(resources))
    }

    func testOrdinaryFullDecodePhotosAreAllPrefetched() async throws {
        let (resources, cache, lease) = try setup(held: 0, budget: 640 << 20)
        defer { withExtendedLifetime(lease) {} }
        let first = try picture("0.gif", .gif)                                         // 8 MB each
        let gifs = try (0..<40).map { i -> FileImageSource in
            let url = dir.appendingPathComponent("g\(i).gif")
            try FileManager.default.copyItem(at: first, to: url)
            return FileImageSource(url: url)
        }
        await cache.prefetch(gifs, maxPixelSize: 64)
        for gif in gifs { while await cache.hasJobForTesting(for: gif, maxPixelSize: 64) { await Task.yield() } }
        let made = await cache.statistics().misses
        XCTAssertEqual(made, 40)
        XCTAssertEqual(resources.snapshot().pendingWaiterCount, 0)
    }

    /// Other work that never stops must not keep a photo on screen blank.
    func testABigPhotoOnScreenGetsItsTurnWhileOthersKeepArriving() async throws {
        let (resources, cache, lease) = try setup(held: 40 << 20)
        defer { withExtendedLifetime(lease) {} }
        let done = OSAllocatedUnfairLock(initialState: false)
        let owner = ImageResourceOwner()
        let traffic = (0..<3).map { _ in
            Task {
                while !done.withLock({ $0 }) {
                    let work = try await resources.reserve(bytes: 1 << 20, owner: owner, category: .thumbnail,
                                                           priority: .visible, policy: .bounded)
                    try await Task.sleep(for: .milliseconds(5))      // the length of a small decode
                    work.release()
                }
            }
        }
        while resources.snapshot().activeDiscretionaryOperationCount == 0 { await Task.yield() }
        let gif = FileImageSource(url: try picture("big.gif", .gif, side: 2200))
        _ = try await cache.thumbnail(for: gif, maxPixelSize: 64, priority: .visible)
        done.withLock { $0 = true }
        for task in traffic { try await task.value }
    }
}

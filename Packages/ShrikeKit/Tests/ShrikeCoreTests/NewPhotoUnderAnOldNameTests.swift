//
//  NewPhotoUnderAnOldNameTests.swift
//  ShrikeCoreTests
//
//  A large photo takes the name of a small one. Nobody has to say so: it is
//  decoded in its own size, not in the one that was measured before.
//

import CoreGraphics
import ImageIO
import XCTest
@testable import ShrikeCore

final class NewPhotoUnderAnOldNameTests: XCTestCase {
    func testALargePhotoIsNotDecodedSmall() async throws {
        let dir = TestScratch.directory.appendingPathComponent("oldname-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        func photo(_ name: String, _ width: Int) throws -> URL {
            let url = dir.appendingPathComponent(name)
            let context = try XCTUnwrap(CGContext(data: nil, width: width, height: 100, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                                  bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
            let to = try XCTUnwrap(CGImageDestinationCreateWithURL(url as CFURL, "public.jpeg" as CFString, 1, nil))
            CGImageDestinationAddImage(to, try XCTUnwrap(context.makeImage()), nil)
            XCTAssertTrue(CGImageDestinationFinalize(to))
            return url
        }
        let url = try photo("a.jpg", 400), other = try photo("b.jpg", 300)
        let queue = DecodeQueue(windowRadius: 1), sources = [url, other].map { FileImageSource(url: $0) }
        await queue.setNavigation(list: sources, currentIndex: 0)
        let first = try await queue.jumpToEntry(index: 0).image.width
        XCTAssertEqual(first, 400)
        let deadline = Date().addingTimeInterval(4)
        while await !queue.dimensionCacheContains(id: sources[0].id), Date() < deadline { try? await Task.sleep(for: .milliseconds(5)) }
        _ = try FileManager.default.replaceItemAt(url, withItemAt: try photo(".new.jpg", 1600))
        await queue.setNavigation(list: [sources[1]], currentIndex: 0)      // out of the cache; the size is remembered
        await queue.setNavigation(list: sources, currentIndex: 0)
        let second = try await queue.jumpToEntry(index: 0).image.width
        XCTAssertEqual(second, 1600)
    }
}

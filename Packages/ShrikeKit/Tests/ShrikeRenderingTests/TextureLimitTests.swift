//
//  TextureLimitTests.swift
//  ShrikeRenderingTests
//
//  Metal ends the process when a texture is one pixel over its limit, so a
//  panorama at 100 % closed the app. No upload may ask for more than the
//  limit, and the zoom maths must still use the photo's real size.
//

import XCTest
import CoreGraphics
import Metal
@testable import ShrikeRendering

final class TextureLimitTests: XCTestCase {

    /// Left half red, right half blue, opaque sRGB.
    private func image(width: Int, height: Int, bits: Int = 8) throws -> CGImage {
        let ctx = try XCTUnwrap(CGContext(
            data: nil, width: width, height: height, bitsPerComponent: bits, bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        ctx.setFillColor(CGColor(srgbRed: 1, green: 0, blue: 0, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        ctx.setFillColor(CGColor(srgbRed: 0, green: 0, blue: 1, alpha: 1))
        ctx.fill(CGRect(x: width / 2, y: 0, width: width - width / 2, height: height))
        return try XCTUnwrap(ctx.makeImage())
    }

    /// The bytes of one texel of an 8-bit texture.
    private func texel(_ display: DisplayTexture, x: Int, y: Int) throws -> [UInt8] {
        let device = display.storage.device
        let queue = try XCTUnwrap(device.makeCommandQueue())
        let buffer = try XCTUnwrap(device.makeBuffer(length: 256, options: .storageModeShared))
        let commands = try XCTUnwrap(queue.makeCommandBuffer())
        let blit = try XCTUnwrap(commands.makeBlitCommandEncoder())
        blit.copy(from: display.storage, sourceSlice: 0, sourceLevel: 0, sourceOrigin: MTLOrigin(x: x, y: y, z: 0),
                  sourceSize: MTLSize(width: 1, height: 1, depth: 1), to: buffer, destinationOffset: 0,
                  destinationBytesPerRow: 256, destinationBytesPerImage: 256)
        blit.endEncoding()
        commands.commit()
        commands.waitUntilCompleted()
        return (0..<4).map { buffer.contents().load(fromByteOffset: $0, as: UInt8.self) }
    }

    func testTheSizeRuleNeverPassesTheLimit() {
        func size(_ w: Int, _ h: Int, _ edge: Int?) -> [Int] {
            let s = DisplayTextureFactory.textureSize(width: w, height: h, maxLongEdge: edge, limit: 16_384)
            return [s.width, s.height]
        }
        // Without the limit the full size was asked for.
        XCTAssertEqual(DisplayTextureFactory.cappedSize(width: 16_385, height: 100, maxLongEdge: nil).width, 16_385)
        XCTAssertEqual(size(16_384, 16_384, nil), [16_384, 16_384], "exactly the limit is left alone")
        XCTAssertEqual(size(16_385, 100, nil), [16_384, 100])
        XCTAssertEqual(size(20_000, 500, nil), [16_384, 410])
        XCTAssertEqual(size(500, 20_000, nil), [410, 16_384])
        XCTAssertEqual(size(40_000, 1, nil), [16_384, 1], "never below one pixel")
        XCTAssertEqual(size(20_000, 500, 18_000), [16_384, 410], "a caller's larger cap does not win")
        XCTAssertEqual(size(20_000, 500, 4096), [4096, 102], "a smaller cap still does")
        XCTAssertEqual(size(20_000, 500, 0), [16_384, 410])
        XCTAssertEqual(size(4000, 3000, nil), [4000, 3000], "normal photos are not touched")
    }

    func testPhotosOverTheLimitGetATexture() throws {
        guard DisplayTextureFactory.device != nil else { throw XCTSkip("no Metal device") }
        let limit = DisplayTextureFactory.maxTextureEdge
        XCTAssertGreaterThanOrEqual(limit, 8192)
        for (width, height) in [(16_385, 2), (20_000, 500), (500, 20_000)] {
            let photo = try image(width: width, height: height)
            let made = try XCTUnwrap(DisplayTextureFactory.make(from: photo, commandQueue: nil, waitUntilCompleted: true),
                                     "\(width) x \(height)")
            XCTAssertLessThanOrEqual(max(made.texture.width, made.texture.height), limit)
            XCTAssertEqual(made.sourceWidth, width, "the real size is kept")
            XCTAssertEqual(made.sourceHeight, height)
            XCTAssertTrue(made.matches(photo))
            let y = made.texture.height / 2
            XCTAssertEqual(try texel(made, x: 2, y: y), [255, 0, 0, 255], "\(width) x \(height): the photo's left edge")
            XCTAssertEqual(try texel(made, x: made.texture.width - 3, y: y), [0, 0, 255, 255], "its right edge")
        }
    }

    /// The turned upload and the 16-bit one use the same rule.
    func testTurnedAndSixteenBitPhotosOverTheLimit() throws {
        guard DisplayTextureFactory.device != nil else { throw XCTSkip("no Metal device") }
        let turned = try XCTUnwrap(DisplayTextureFactory.make(
            from: try image(width: 20_000, height: 100), orientation: .left, commandQueue: nil, waitUntilCompleted: true))
        XCTAssertLessThanOrEqual(turned.texture.height, DisplayTextureFactory.maxTextureEdge)
        XCTAssertEqual(turned.sourceHeight, 20_000)
        let deep = try XCTUnwrap(DisplayTextureFactory.make(
            from: try image(width: 16_385, height: 2, bits: 16), commandQueue: nil, waitUntilCompleted: true))
        XCTAssertEqual(deep.encoding, .linearP3Half)
        XCTAssertLessThanOrEqual(deep.texture.width, DisplayTextureFactory.maxTextureEdge)
    }

    /// 100 % is one photo pixel per screen pixel, also on the edit canvas,
    /// where nobody tells the view the photo's size.
    @MainActor
    func testZoomUsesTheRealSizeWithACappedTexture() throws {
        let photo = try image(width: 20_000, height: 500)
        for knowsSize in [true, false] {
            let view = MetalImageView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
            view.setPlaceholderImage(photo)
            if knowsSize { view.sourcePixelSize = CGSize(width: 20_000, height: 500) }
            view.contentMode = .actualSize
            XCTAssertEqual(view.pixelScale, 1, accuracy: 0.0001)
            let backing = Double(view.layer?.contentsScale ?? 1)
            XCTAssertEqual(Double(view.displayedImageSizeForTesting.width) * backing, 20_000, accuracy: 0.5,
                           "size known: \(knowsSize)")
            XCTAssertEqual(Double(view.displayedImageSizeForTesting.height) * backing, 500, accuracy: 0.5)
        }
    }

    /// Once the texture is as large as the GPU allows, zooming on must not
    /// ask for the full photo again and again.
    @MainActor
    func testNoSharperTextureIsAskedForAtTheLimit() throws {
        let photo = try image(width: 20_000, height: 500)
        let view = MetalImageView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        view.setImage(photo, sourceID: "a")
        view.sourcePixelSize = CGSize(width: 20_000, height: 500)
        view.contentMode = .zoom(4)
        XCTAssertFalse(view.wantsFullResolution)
        // A normal, smaller display texture still asks.
        view.setImage(try image(width: 4096, height: 102), sourceID: "b")
        view.sourcePixelSize = CGSize(width: 20_000, height: 500)
        view.contentMode = .zoom(4)
        XCTAssertTrue(view.wantsFullResolution)
    }
}

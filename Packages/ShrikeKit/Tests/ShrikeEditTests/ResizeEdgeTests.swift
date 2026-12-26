import XCTest
import CoreGraphics
@testable import ShrikeEdit

/// The outer row and column of a resized photo must be as solid as the middle.
final class ResizeEdgeTests: XCTestCase {
    private func solid(_ width: Int, _ height: Int, gray: CGFloat, alpha: CGFloat = 1,
                       space: CFString = CGColorSpace.sRGB,
                       info: CGImageAlphaInfo = .noneSkipLast) throws -> CGImage {
        let cs = try XCTUnwrap(CGColorSpace(name: space))
        let ctx = try XCTUnwrap(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                          bytesPerRow: 0, space: cs, bitmapInfo: info.rawValue))
        ctx.setFillColor(try XCTUnwrap(CGColor(colorSpace: cs, components: [gray, gray, gray, alpha])))
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return try XCTUnwrap(ctx.makeImage())
    }

    /// Premultiplied RGBA bytes of every pixel, in the image's own color space.
    private func pixels(_ image: CGImage) throws -> [UInt8] {
        let w = image.width, h = image.height
        var bytes = [UInt8](repeating: 0, count: w * h * 4)
        try bytes.withUnsafeMutableBytes { raw in
            let ctx = try XCTUnwrap(CGContext(data: raw.baseAddress, width: w, height: h, bitsPerComponent: 8,
                                              bytesPerRow: w * 4, space: try XCTUnwrap(image.colorSpace),
                                              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        }
        return bytes
    }

    private func assertSolid(_ source: CGImage, to width: Int, _ height: Int, value: Int,
                             file: StaticString = #filePath, line: UInt = #line) throws {
        let out = ResizeTool.apply(ResizeSpec(width: width, height: height, interpolation: .lanczos,
                                              preventUpscale: false), to: source)
        XCTAssertEqual(out.width, width, file: file, line: line)
        XCTAssertEqual(out.height, height, file: file, line: line)
        XCTAssertEqual(out.colorSpace?.name, source.colorSpace?.name, file: file, line: line)
        let p = try pixels(out)
        let alphas = stride(from: 3, to: p.count, by: 4).map { p[$0] }
        XCTAssertEqual(alphas.min(), 255, "opaque photo stays opaque", file: file, line: line)
        let colors = p.indices.filter { $0 % 4 != 3 }.map { Int(p[$0]) }
        XCTAssertLessThanOrEqual(abs((colors.min() ?? -99) - value), 1, "darkest", file: file, line: line)
        XCTAssertLessThanOrEqual(abs((colors.max() ?? -99) - value), 1, "lightest", file: file, line: line)
    }

    func testBlackAndWhiteStaySolidWhenReducedAndEnlarged() throws {
        for (gray, value) in [(CGFloat(0), 0), (CGFloat(1), 255)] {
            let source = try solid(400, 300, gray: gray)
            try assertSolid(source, to: 100, 75, value: value)
            try assertSolid(source, to: 133, 101, value: value)
            try assertSolid(source, to: 600, 450, value: value)
            try assertSolid(source, to: 401, 299, value: value)
        }
    }

    func testWideGamutStaysSolid() throws {
        let source = try solid(400, 300, gray: 1, space: CGColorSpace.displayP3)
        try assertSolid(source, to: 100, 75, value: 255)
        try assertSolid(source, to: 600, 450, value: 255)
    }

    func testOtherMethodsStaySolid() throws {
        let source = try solid(400, 300, gray: 1)
        for method in [ResizeSpec(width: 1, height: 1, interpolation: .bicubic, preventUpscale: false).interpolation, .bilinear, .nearest] {
            for (w, h) in [(100, 75), (600, 450)] {
                let out = ResizeTool.apply(ResizeSpec(width: w, height: h, interpolation: method,
                                                      preventUpscale: false), to: source)
                let p = try pixels(out)
                XCTAssertEqual(p.min(), 255, "\(method) \(w)x\(h)")
            }
        }
    }

    func testRealTransparencyIsKeptUpToTheEdge() throws {
        let source = try solid(400, 300, gray: 1, alpha: 0.5, info: .premultipliedLast)
        for (w, h) in [(100, 75), (600, 450)] {
            let out = ResizeTool.apply(ResizeSpec(width: w, height: h, interpolation: .lanczos,
                                                  preventUpscale: false), to: source)
            XCTAssertEqual([out.width, out.height], [w, h])
            let p = try pixels(out)
            let alphas = stride(from: 3, to: p.count, by: 4).map { Int(p[$0]) }
            XCTAssertLessThanOrEqual(abs(alphas.min()! - 128), 2)
            XCTAssertLessThanOrEqual(abs(alphas.max()! - 128), 2)
        }
    }
}

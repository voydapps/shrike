//
//  TransparentPhotoTests.swift
//  ShrikeRenderingTests
//
//  Photos with soft transparent edges, drawn offscreen with the viewer's own
//  shader and pipeline. The reference is CoreGraphics drawing the same image
//  over the same canvas, which is what Preview and the thumbnails show.
//

import XCTest
import AppKit
import Metal
import simd
@testable import ShrikeRendering

final class TransparentPhotoTests: XCTestCase {

    private let srgb = CGColorSpace(name: CGColorSpace.sRGB)!
    private let p3 = CGColorSpace(name: CGColorSpace.displayP3)!
    private let adobe = CGColorSpace(name: CGColorSpace.adobeRGB1998)!

    /// A 4 x 4 image of one colour; components are straight (not premultiplied).
    private func image(_ rgb: [CGFloat], alpha: CGFloat, space: CGColorSpace, bits: Int = 8) throws -> CGImage {
        let ctx = try XCTUnwrap(CGContext(data: nil, width: 4, height: 4, bitsPerComponent: bits, bytesPerRow: 0,
                                          space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        ctx.setFillColor(try XCTUnwrap(CGColor(colorSpace: space, components: rgb + [alpha])))
        ctx.fill(CGRect(x: 0, y: 0, width: 4, height: 4))
        return try XCTUnwrap(ctx.makeImage())
    }

    /// `grey`: the canvas, a gamma-encoded grey level.
    private func linear(_ grey: Double) -> MTLClearColor {
        let v = grey <= 0.04045 ? grey / 12.92 : pow((grey + 0.055) / 1.055, 2.4)
        return MTLClearColor(red: v, green: v, blue: v, alpha: 1)
    }

    /// Draws the quads in one pass over the canvas; the RGB bytes (Display P3)
    /// of the middle pixel.
    private func draw(_ quads: [(CGImage, Float)], canvas: Double) throws -> [Int] {
        let pipelines = try XCTUnwrap(MetalPipelines.shared)
        let device = try XCTUnwrap(DisplayTextureFactory.device)
        let queue = try XCTUnwrap(device.makeCommandQueue())
        let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm_srgb, width: 8, height: 8, mipmapped: false)
        desc.usage = [.renderTarget, .shaderRead]
        desc.storageMode = .private
        let target = try XCTUnwrap(device.makeTexture(descriptor: desc))
        let quad: [Float] = [-1, -1, 0, 1, 1, -1, 1, 1, -1, 1, 0, 0, 1, 1, 1, 0]
        let vertices = try XCTUnwrap(device.makeBuffer(bytes: quad, length: quad.count * 4, options: .storageModeShared))
        let commands = try XCTUnwrap(queue.makeCommandBuffer())
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = target
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].storeAction = .store
        pass.colorAttachments[0].clearColor = linear(canvas)
        let encoder = try XCTUnwrap(commands.makeRenderCommandEncoder(descriptor: pass))
        encoder.setRenderPipelineState(pipelines.pipeline8)
        encoder.setVertexBuffer(vertices, offset: 0, index: 0)
        encoder.setFragmentSamplerState(pipelines.sampler, index: 0)
        for (photo, alpha) in quads {
            let display = try XCTUnwrap(DisplayTextureFactory.make(from: photo, commandQueue: nil, waitUntilCompleted: true))
            MetalImageView.encodeQuad(encoder, display: display, transform: matrix_identity_float4x4,
                                      alpha: alpha, canvas: linear(canvas), frame: .bgra8Unorm_srgb)
        }
        encoder.endEncoding()
        let buffer = try XCTUnwrap(device.makeBuffer(length: 256 * 8, options: .storageModeShared))
        let blit = try XCTUnwrap(commands.makeBlitCommandEncoder())
        blit.copy(from: target, sourceSlice: 0, sourceLevel: 0, sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0),
                  sourceSize: MTLSize(width: 8, height: 8, depth: 1), to: buffer, destinationOffset: 0,
                  destinationBytesPerRow: 256, destinationBytesPerImage: 256 * 8)
        blit.endEncoding()
        commands.commit()
        commands.waitUntilCompleted()
        let at = 4 * 256 + 4 * 4
        return [2, 1, 0].map { Int(buffer.contents().load(fromByteOffset: at + $0, as: UInt8.self)) }
    }

    /// CoreGraphics over the same canvas, Display P3 bytes.
    private func reference(_ photo: CGImage, canvas: Double) throws -> [Int] {
        let ctx = try XCTUnwrap(CGContext(data: nil, width: 4, height: 4, bitsPerComponent: 8, bytesPerRow: 16,
                                          space: p3, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        let c = CGFloat(canvas)
        ctx.setFillColor(try XCTUnwrap(CGColor(colorSpace: p3, components: [c, c, c, 1])))
        ctx.fill(CGRect(x: 0, y: 0, width: 4, height: 4))
        ctx.draw(photo, in: CGRect(x: 0, y: 0, width: 4, height: 4))
        let bytes = try XCTUnwrap(ctx.data).assumingMemoryBound(to: UInt8.self)
        return (0..<3).map { Int(bytes[2 * 16 + 2 * 4 + $0]) }
    }

    private func assertClose(_ a: [Int], _ b: [Int], _ tolerance: Int, _ what: String, line: UInt = #line) {
        let worst = zip(a, b).map { abs($0 - $1) }.max() ?? 0
        XCTAssertLessThanOrEqual(worst, tolerance, "\(what): drawn \(a), expected \(b)", line: line)
    }

    /// The colour is already multiplied by its alpha when it reaches the
    /// shader: the reason a second multiply was wrong.
    @MainActor
    func testUploadedColoursArePremultiplied() throws {
        #if DEBUG
        let view = MetalImageView(frame: NSRect(x: 0, y: 0, width: 64, height: 64))
        view.image = try image([1, 1, 1], alpha: 0.5, space: srgb)
        let bytes = try XCTUnwrap(view.lastUploadedBytesForTesting)
        XCTAssertEqual(Double(bytes.x), 128, accuracy: 1.5)
        XCTAssertEqual(Double(bytes.w), 128, accuracy: 1.5)
        #endif
    }

    func testTransparentPhotosMatchCoreGraphics() throws {
        guard MetalPipelines.shared != nil else { throw XCTSkip("no Metal device") }
        let colours: [[CGFloat]] = [[1, 1, 1], [0, 0, 0], [0.8, 0.4, 0.2], [0.1, 0.9, 0.3]]
        for (name, space, bits) in [("sRGB", srgb, 8), ("P3", p3, 8), ("sRGB 16-bit", srgb, 16), ("Adobe RGB", adobe, 8)] {
            for rgb in colours {
                for alpha in [0, 0.25, 0.5, 0.9, 1] as [CGFloat] {
                    for canvas in [0, 0.11, 0.96] {   // black, the dark and the light window canvas
                        let photo = try image(rgb, alpha: alpha, space: space, bits: bits)
                        assertClose(try draw([(photo, 1)], canvas: canvas), try reference(photo, canvas: canvas), 3,
                                    "\(name) \(rgb) alpha \(alpha) on \(canvas)")
                    }
                }
            }
        }
    }

    /// The other two ways a photo reaches the texture: colours stored without
    /// their alpha (PNG), and an 8-bit RGB space that is not sRGB or P3 by
    /// name, which Core Image converts first.
    func testStraightAlphaAndUnnamedProfiles() throws {
        guard MetalPipelines.shared != nil else { throw XCTSkip("no Metal device") }
        let unnamed = try XCTUnwrap(CGColorSpace(
            calibratedRGBWhitePoint: [0.9505, 1, 1.089], blackPoint: nil, gamma: [2.2, 2.2, 2.2],
            matrix: [0.4124, 0.2126, 0.0193, 0.3576, 0.7152, 0.1192, 0.1805, 0.0722, 0.9505]))
        for (name, space, info) in [("straight sRGB", srgb, CGImageAlphaInfo.last), ("unnamed", unnamed, .last),
                                    ("unnamed premultiplied", unnamed, .premultipliedLast)] {
            for alpha in [64, 128, 230] {
                let k = info == .last ? 255 : alpha
                let pixel = [204 * k / 255, 102 * k / 255, 51 * k / 255, alpha].map { UInt8($0) }
                let provider = try XCTUnwrap(CGDataProvider(data: Data((0..<16).flatMap { _ in pixel }) as CFData))
                let photo = try XCTUnwrap(CGImage(width: 4, height: 4, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: 16,
                    space: space, bitmapInfo: CGBitmapInfo(rawValue: info.rawValue), provider: provider, decode: nil,
                    shouldInterpolate: false, intent: .defaultIntent))
                for canvas in [0, 0.96] {
                    assertClose(try draw([(photo, 1)], canvas: canvas), try reference(photo, canvas: canvas), 4,
                                "\(name) alpha \(alpha) on \(canvas)")
                }
            }
        }
    }

    /// The numbers of the report: white at 50 % on black.
    func testHalfWhiteOnBlackIsMiddleGrey() throws {
        guard MetalPipelines.shared != nil else { throw XCTSkip("no Metal device") }
        let half = try image([1, 1, 1], alpha: 0.5, space: srgb)
        assertClose(try draw([(half, 1)], canvas: 0), [128, 128, 128], 1, "8-bit")
        assertClose(try draw([(try image([1, 1, 1], alpha: 0.5, space: srgb, bits: 16), 1)], canvas: 0), [128, 128, 128], 1, "16-bit")
    }

    /// The cross-fade mixes in linear light, exactly as before for opaque
    /// photos, and lands on the plain picture at both ends.
    func testFades() throws {
        guard MetalPipelines.shared != nil else { throw XCTSkip("no Metal device") }
        let white = try image([1, 1, 1], alpha: 1, space: srgb), black = try image([0, 0, 0], alpha: 1, space: srgb)
        func encoded(_ v: Double) -> Int { Int(((v <= 0.0031308 ? v * 12.92 : 1.055 * pow(v, 1 / 2.4) - 0.055) * 255).rounded()) }
        for t in [0.25, 0.5, 0.75] {
            let grey = encoded(t)
            assertClose(try draw([(white, Float(t))], canvas: 0), [grey, grey, grey], 1, "white at \(t)")
            // Out: black at 1 - t; in: white at t.
            let both = encoded(t)
            assertClose(try draw([(black, Float(1 - t)), (white, Float(t))], canvas: 0), [both, both, both], 1, "cross-fade \(t)")
        }
        let soft = try image([0.8, 0.4, 0.2], alpha: 0.5, space: srgb)
        assertClose(try draw([(soft, 0)], canvas: 0.96), [245, 245, 245], 1, "faded out: the canvas")
        assertClose(try draw([(soft, 0), (soft, 1)], canvas: 0.96), try reference(soft, canvas: 0.96), 3, "faded in")
        // Half faded lies between the canvas and the photo.
        let mid = try draw([(soft, 0.5)], canvas: 0)[0], full = try draw([(soft, 1)], canvas: 0)[0]
        XCTAssertGreaterThan(mid, 0)
        XCTAssertLessThan(mid, full)
    }

    // MARK: Edges, drawn smaller and larger

    /// The fragment of the released version, for pixels that must not change.
    private static let releasedPipeline: (any MTLRenderPipelineState)? = {
        guard let device = DisplayTextureFactory.device,
              let library = try? device.makeLibrary(source: """
              #include <metal_stdlib>
              using namespace metal;
              struct VertexIn { float2 position [[attribute(0)]]; float2 texCoord [[attribute(1)]]; };
              struct VertexOut { float4 position [[position]]; float2 texCoord; };
              vertex VertexOut v(VertexIn in [[stage_in]], constant float4x4 &t [[buffer(1)]]) {
                  VertexOut out; out.position = t * float4(in.position, 0.0, 1.0); out.texCoord = in.texCoord; return out; }
              struct U { float3x3 toP3; float4 canvas; float alpha; };
              fragment float4 f(VertexOut in [[stage_in]], texture2d<float, access::sample> tex [[texture(0)]],
                                sampler s [[sampler(0)]], constant U &u [[buffer(0)]]) {
                  float4 c = tex.sample(s, in.texCoord); return float4(u.toP3 * c.rgb, c.a * u.alpha); }
              """, options: nil) else { return nil }
        let vertices = MTLVertexDescriptor()
        vertices.attributes[0].format = .float2
        vertices.attributes[1].format = .float2
        vertices.attributes[1].offset = 8
        vertices.layouts[0].stride = 16
        let desc = MTLRenderPipelineDescriptor()
        desc.vertexFunction = library.makeFunction(name: "v")
        desc.fragmentFunction = library.makeFunction(name: "f")
        desc.vertexDescriptor = vertices
        let color = desc.colorAttachments[0]!
        color.pixelFormat = .bgra8Unorm_srgb
        color.isBlendingEnabled = true
        color.sourceRGBBlendFactor = .sourceAlpha
        color.sourceAlphaBlendFactor = .one
        color.destinationRGBBlendFactor = .oneMinusSourceAlpha
        color.destinationAlphaBlendFactor = .oneMinusSourceAlpha
        return try? device.makeRenderPipelineState(descriptor: desc)
    }()

    /// The photo filling a `size` x `size` frame; RGBA bytes (Display P3).
    private func frame(_ photo: CGImage, size: Int, canvas: Double, alpha: Float = 1, released: Bool = false) throws -> [UInt8] {
        let pipelines = try XCTUnwrap(MetalPipelines.shared)
        let display = try XCTUnwrap(DisplayTextureFactory.make(from: photo, commandQueue: nil, waitUntilCompleted: true))
        let device = display.storage.device
        let queue = try XCTUnwrap(device.makeCommandQueue()), commands = try XCTUnwrap(queue.makeCommandBuffer())
        let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm_srgb, width: size, height: size, mipmapped: false)
        desc.usage = [.renderTarget]
        desc.storageMode = .private
        let target = try XCTUnwrap(device.makeTexture(descriptor: desc))
        let quad: [Float] = [-1, -1, 0, 1, 1, -1, 1, 1, -1, 1, 0, 0, 1, 1, 1, 0]
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = target
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].storeAction = .store
        pass.colorAttachments[0].clearColor = linear(canvas)
        let encoder = try XCTUnwrap(commands.makeRenderCommandEncoder(descriptor: pass))
        encoder.setRenderPipelineState(released ? try XCTUnwrap(Self.releasedPipeline) : pipelines.pipeline8)
        encoder.setVertexBuffer(try XCTUnwrap(device.makeBuffer(bytes: quad, length: 64, options: .storageModeShared)), offset: 0, index: 0)
        encoder.setFragmentSamplerState(pipelines.sampler, index: 0)
        MetalImageView.encodeQuad(encoder, display: display, transform: matrix_identity_float4x4, alpha: alpha, canvas: linear(canvas), frame: .bgra8Unorm_srgb)
        encoder.endEncoding()
        let row = (size * 4 + 255) / 256 * 256
        let buffer = try XCTUnwrap(device.makeBuffer(length: row * size, options: .storageModeShared))
        let blit = try XCTUnwrap(commands.makeBlitCommandEncoder())
        blit.copy(from: target, sourceSlice: 0, sourceLevel: 0, sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0),
                  sourceSize: MTLSize(width: size, height: size, depth: 1), to: buffer, destinationOffset: 0,
                  destinationBytesPerRow: row, destinationBytesPerImage: row * size)
        blit.endEncoding()
        commands.commit()
        commands.waitUntilCompleted()
        let bytes = buffer.contents().assumingMemoryBound(to: UInt8.self)
        return (0..<size).flatMap { y in (0..<size).flatMap { x -> [UInt8] in
            let at = y * row + x * 4
            return [bytes[at + 2], bytes[at + 1], bytes[at], bytes[at + 3]]
        } }
    }

    /// CoreGraphics drawing the same frame.
    private func drawn(_ photo: CGImage, size: Int, canvas: Double) throws -> [UInt8] {
        let ctx = try XCTUnwrap(CGContext(data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: size * 4,
                                          space: p3, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        let c = CGFloat(canvas), box = CGRect(x: 0, y: 0, width: size, height: size)
        ctx.setFillColor(try XCTUnwrap(CGColor(colorSpace: p3, components: [c, c, c, 1])))
        ctx.fill(box)
        // Not `.high`: made smaller, that one draws shapes about 2 % too small.
        ctx.interpolationQuality = .medium
        ctx.draw(photo, in: box)
        return Array(UnsafeRawBufferPointer(start: try XCTUnwrap(ctx.data), count: size * size * 4))
    }

    /// A circle with a smooth edge on nothing.
    private func circle(_ rgb: [CGFloat], _ space: CGColorSpace, size: Int = 200) throws -> CGImage {
        let ctx = try XCTUnwrap(CGContext(data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: 0,
                                          space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        ctx.setFillColor(try XCTUnwrap(CGColor(colorSpace: space, components: rgb + [1])))
        ctx.fillEllipse(in: CGRect(x: 20.3, y: 20.3, width: CGFloat(size) - 40.6, height: CGFloat(size) - 40.6))
        return try XCTUnwrap(ctx.makeImage())
    }

    /// No fringe: an edge pixel lies between the shape and the canvas, and on
    /// average the edge is as light as CoreGraphics draws it.
    func testSoftEdgesHaveNoFringeAtAnySize() throws {
        guard MetalPipelines.shared != nil else { throw XCTSkip("no Metal device") }
        for (name, space) in [("sRGB", srgb), ("P3", p3), ("Adobe RGB", adobe)] {
            for rgb in [[1, 1, 1], [0, 0, 0], [0.8, 0.8, 0.8], [0.8, 0.3, 0.2]] as [[CGFloat]] {
                let photo = try circle(rgb, space)
                for canvas in [0, 0.11, 0.96] {
                    let ground = Int((canvas * 255).rounded())
                    for size in [74, 200, 600] {   // 0.37x, 1x, 3x
                        let ours = try frame(photo, size: size, canvas: canvas), theirs = try drawn(photo, size: size, canvas: canvas)
                        let middle = (size / 2 * size + size / 2) * 4
                        var outside = 0, sum = [0, 0, 0], edge = 0
                        for at in stride(from: 0, to: ours.count, by: 4) {
                            let isEdge = (0..<3).contains { abs(Int(theirs[at + $0]) - ground) > 2 }
                                && (0..<3).contains { abs(Int(theirs[at + $0]) - Int(theirs[middle + $0])) > 2 }
                            if isEdge { edge += 1 }
                            for k in 0..<3 {
                                let v = Int(ours[at + k]), shape = Int(ours[middle + k])
                                if v < min(shape, ground) - 2 || v > max(shape, ground) + 2 { outside += 1 }
                                // Every pixel, not only the reference's edge: made smaller, the
                                // two filters put the edge on slightly different pixels.
                                // One level is rounding, also all over the inside.
                                let off = v - Int(theirs[at + k])
                                if abs(off) > 1 { sum[k] += off }
                            }
                        }
                        let what = "\(name) \(rgb) on \(canvas) at \(size)"
                        XCTAssertEqual(outside, 0, "\(what): pixels lighter or darker than shape and canvas")
                        let mean = sum.map { Double($0) / Double(max(1, edge)) }
                        let worst = mean.map(abs).max() ?? 0
                        XCTAssertLessThan(worst, 4, "\(what): mean edge error \(mean)")
                    }
                }
            }
        }
    }

    /// Photos without transparency keep every byte of the released version,
    /// whatever their kind and size on screen, and half faded too.
    func testOpaquePhotosKeepEveryByte() throws {
        guard MetalPipelines.shared != nil, Self.releasedPipeline != nil else { throw XCTSkip("no Metal device") }
        func pattern(_ space: CGColorSpace, bits: Int, _ info: CGImageAlphaInfo) throws -> CGImage {
            let ctx = try XCTUnwrap(CGContext(data: nil, width: 200, height: 200, bitsPerComponent: bits, bytesPerRow: 0,
                                              space: space, bitmapInfo: info.rawValue))
            for y in 0..<20 { for x in 0..<20 {
                ctx.setFillColor(try XCTUnwrap(CGColor(colorSpace: space, components: [CGFloat(x) / 19, CGFloat(y) / 19, CGFloat((x * 7 + y * 3) % 20) / 19, 1])))
                ctx.fill(CGRect(x: x * 10, y: y * 10, width: 10, height: 10))
            } }
            return try XCTUnwrap(ctx.makeImage())
        }
        let kinds: [(String, CGColorSpace, Int, CGImageAlphaInfo)] = [
            ("sRGB", srgb, 8, .noneSkipLast), ("sRGB with an alpha channel", srgb, 8, .premultipliedLast), ("P3", p3, 8, .noneSkipLast),
            ("Adobe RGB", adobe, 8, .noneSkipLast), ("ProPhoto 16", CGColorSpace(name: CGColorSpace.rommrgb)!, 16, .noneSkipLast)]
        for (name, space, bits, info) in kinds {
            let photo = try pattern(space, bits: bits, info)
            for size in [74, 200, 600] {
                for fade in [1, 0.3] as [Float] {
                    let now = try frame(photo, size: size, canvas: 0.11, alpha: fade)
                    let released = try frame(photo, size: size, canvas: 0.11, alpha: fade, released: true)
                    let different = zip(now, released).filter { $0 != $1 }.count
                    XCTAssertEqual(different, 0, "\(name) at \(size), fade \(fade)")
                }
            }
        }
    }
}

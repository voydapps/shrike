//
//  CompareRefillPictureTests.swift
//  ShrikeUITests
//
//  WINDOW TEST: it shows a Compare window for a few seconds, without taking
//  the keys. The window is open already when it gets other photos: the new
//  panes must show their pictures, seen in the window's own pixels.
//

import XCTest
import AppKit
import ImageIO
@testable import ShrikeUI
@testable import ShrikeCore

@MainActor
final class CompareRefillPictureTests: XCTestCase {

    /// A picture of this window as it is on the screen (no permission needed for one's own).
    private func pixels(_ window: NSWindow) -> CGImage? {
        typealias Capture = @convention(c) (CGRect, UInt32, UInt32, UInt32) -> Unmanaged<CGImage>?
        guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "CGWindowListCreateImage") else { return nil }
        // Only this window; without its shadow, one pixel per point.
        return unsafeBitCast(symbol, to: Capture.self)(.null, 8, UInt32(window.windowNumber), 1 | 16)?.takeRetainedValue()
    }

    /// Mean brightness, 0 to 255, around the middle of `pane`.
    private func brightness(_ image: CGImage, _ pane: ComparePane, in window: NSWindow) -> Int {
        let frame = pane.view.convert(pane.view.bounds, to: nil)
        let scale = CGFloat(image.width) / window.frame.width
        let middle = CGRect(x: (frame.midX - 20) * scale, y: (window.frame.height - frame.midY - 20) * scale, width: 40 * scale, height: 40 * scale)
        guard let cut = image.cropping(to: middle) else { return -1 }
        var one = [UInt8](repeating: 0, count: 4)
        let context = CGContext(data: &one, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.interpolationQuality = .medium
        context.draw(cut, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        return (Int(one[0]) + Int(one[1]) + Int(one[2])) / 3
    }

    func testARefilledWindowShowsItsPictures() async throws {
        try XCTSkipIf(ProcessInfo.processInfo.environment["GITHUB_ACTIONS"] == "true", "needs a screen that really draws the window")
        let dir = TestScratch.directory.appendingPathComponent("refill-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        var groups: [ImageGroup] = []
        for i in 0..<12 {
            // Small ones are read at once: their picture comes while the pane is new.
            let side = [3000, 300, 900, 300, 60, 300][i / 2]
            let context = CGContext(data: nil, width: side, height: side * 2 / 3, bitsPerComponent: 8, bytesPerRow: 0,
                                    space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
            for n in 0..<600 {
                context.setFillColor(CGColor(red: 0.6 + CGFloat(n % 5) / 12, green: 0.6 + CGFloat(i) / 40, blue: 0.7, alpha: 1))
                context.fill(CGRect(x: (n * 137) % 3000, y: (n * 91) % 2000, width: 500, height: 400))
            }
            let url = dir.appendingPathComponent("\(i).jpg")
            let to = CGImageDestinationCreateWithURL(url as CFURL, "public.jpeg" as CFString, 1, nil)!
            CGImageDestinationAddImage(to, context.makeImage()!, nil)
            XCTAssertTrue(CGImageDestinationFinalize(to))
            groups.append(ImageGroup(primary: url))
        }
        let services = ShrikeServices.makeDefault(), presents = CompareWindow.presentsWindows
        CompareWindow.presentsWindows = false
        defer { CompareWindow.presentsWindows = presents }
        func open(_ at: Int) -> CompareWindow {
            CompareWindow.open(CompareRequest(list: groups, shown: [at, at + 1], truncated: false), services: services, origin: nil,
                               frame: NSRect(x: 40, y: 60, width: 1000, height: 560))
        }
        let window = open(0)
        defer { window.close() }
        window.orderFrontRegardless()   // not the key window
        try await Task.sleep(for: .milliseconds(1500))   // on purpose: until the first frames are on the screen
        for at in [0, 2, 4, 6, 8, 10, 2, 6] {
            if at > 0 { _ = open(at) }
            let end = Date().addingTimeInterval(3)
            var seen: [Int] = []
            repeat {
                try await Task.sleep(for: .milliseconds(500))   // on purpose: what is there then stays there
                guard let image = pixels(window) else { throw XCTSkip("the screen can't be read here") }
                seen = window.panes.map { brightness(image, $0, in: window) }
            } while (seen.contains { $0 < 60 }) && Date() < end
            XCTAssertEqual(window.panes.count, 2)
            XCTAssertFalse(seen.contains { $0 < 60 }, "opened with \(at): a pane is black, \(seen)")
        }
    }
}

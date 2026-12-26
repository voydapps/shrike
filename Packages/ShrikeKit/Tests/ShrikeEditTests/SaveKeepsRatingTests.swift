import XCTest
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
import ShrikeCore
@testable import ShrikeEdit

/// A save by Shrike itself never loses the photo's stars.
final class SaveKeepsRatingTests: XCTestCase {
    func testInPlaceSaveLosslessRotateAndSaveAsKeepTheRating() async throws {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent("save-rating-\(UUID().uuidString)")
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: dir) }
        let photo = dir.appendingPathComponent("a.jpg"), copy = dir.appendingPathComponent("b.jpg")
        let ctx = try XCTUnwrap(CGContext(data: nil, width: 64, height: 48, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        let dest = try XCTUnwrap(CGImageDestinationCreateWithURL(photo as CFURL, UTType.jpeg.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(dest, try XCTUnwrap(ctx.makeImage()), [
            kCGImagePropertyExifDictionary: [kCGImagePropertyExifDateTimeOriginal: "2021:03:04 05:06:07"],
        ] as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(dest))

        // Attributes off: only the stored row can answer.
        let store = try MetadataStore(databaseURL: dir.appendingPathComponent("m.sqlite"),
                                      writeFileAttributes: { false })
        try await store.setRating(4, for: photo)
        let exporter = ImageExporter(backupStore: nil, metadataStore: store)
        let crop = EditRecipe(operations: [.crop(CropRect(originX: 0, originY: 0, width: 0.5, height: 0.5))])

        try await exporter.export(recipe: crop, from: photo, to: photo, format: .jpeg)
        let saved = try await store.rating(for: photo)
        XCTAssertEqual(saved, 4, "in-place save")
        _ = try await LosslessRotator().rotate(url: photo, quarters: 1)
        let turned = try await store.rating(for: photo)
        XCTAssertEqual(turned, 4, "lossless rotate")
        try await exporter.export(recipe: crop, from: photo, to: copy, format: .jpeg)
        let saveAs = try await store.rating(for: copy)
        XCTAssertEqual(saveAs, 4, "save as")
    }
}

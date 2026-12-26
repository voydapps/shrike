import XCTest
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
@testable import ShrikeEdit

/// "Remove location" matches position fields by name in any XMP namespace.
/// The namespaces and names here are made up for the test.
final class RemoveLocationXMPTests: XCTestCase {
    private var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("xmp-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: dir) }

    private let packet = """
    <x:xmpmeta xmlns:x="adobe:ns:meta/">
     <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
      <rdf:Description rdf:about=""
        xmlns:flying-thing="http://example.test/flying/1.0/"
        xmlns:other="http://example.test/other/1.0/"
        flying-thing:GpsLatitude="+45.1234567"
        flying-thing:gpslongitude="+7.7654321"
        flying-thing:RelativeAltitude="+31.50"
        flying-thing:HomeLATITUDE="+45.2222222"
        flying-thing:home_gps_position="45.3,7.3"
        flying-thing:LastGPSFix="45.4,7.4"
        flying-thing:Speed="12.5"
        other:ISOSpeedLatitudeyyy="200"
        other:ExposureLatitude="3"
        other:SettingPreset="keepme"
        other:LoggingPath="keep-too">
       <other:Takeoff rdf:parseType="Resource">
        <flying-thing:GpsLatitude>+45.5555555</flying-thing:GpsLatitude>
        <flying-thing:Note>stays</flying-thing:Note>
       </other:Takeoff>
       <other:Track>
        <rdf:Seq>
         <rdf:li rdf:parseType="Resource">
          <flying-thing:GpsLongitude>+7.6666666</flying-thing:GpsLongitude>
          <flying-thing:Note>list-stays</flying-thing:Note>
         </rdf:li>
        </rdf:Seq>
       </other:Track>
      </rdf:Description>
     </rdf:RDF>
    </x:xmpmeta>
    """

    private func source() throws -> URL {
        let url = dir.appendingPathComponent("in.jpg")
        let ctx = try XCTUnwrap(CGContext(data: nil, width: 8, height: 8, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        let meta = try XCTUnwrap(CGImageMetadataCreateFromXMPData(Data(packet.utf8) as CFData))
        let dest = try XCTUnwrap(CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil))
        CGImageDestinationAddImageAndMetadata(dest, try XCTUnwrap(ctx.makeImage()), meta, nil)
        XCTAssertTrue(CGImageDestinationFinalize(dest))
        return url
    }

    /// Writes a picture with `metadata` and returns the XMP found in the new file.
    private func written(_ metadata: CGImageMetadata) throws -> String {
        let url = dir.appendingPathComponent("out-\(UUID().uuidString).jpg")
        let ctx = try XCTUnwrap(CGContext(data: nil, width: 8, height: 8, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        let dest = try XCTUnwrap(CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil))
        CGImageDestinationAddImageAndMetadata(dest, try XCTUnwrap(ctx.makeImage()), metadata, nil)
        XCTAssertTrue(CGImageDestinationFinalize(dest))
        let src = try XCTUnwrap(CGImageSourceCreateWithURL(url as CFURL, nil))
        let back = try XCTUnwrap(CGImageSourceCopyMetadataAtIndex(src, 0, nil))
        let data = try XCTUnwrap(CGImageMetadataCreateXMPData(back, nil)) as Data
        return String(decoding: data, as: UTF8.self)
    }

    func testPositionFieldsGoInAnyNamespaceAndAnyCase() throws {
        let url = try source()
        let kept = try written(try XCTUnwrap(ExportMetadata.metadata(from: url, removeLocation: false)))
        for value in ["45.1234567", "7.7654321", "31.50", "45.2222222", "45.3,7.3", "45.4,7.4", "45.5555555", "7.6666666"] {
            XCTAssertTrue(kept.contains(value), "the test file must carry \(value)")
        }
        let out = try written(try XCTUnwrap(ExportMetadata.metadata(from: url, removeLocation: true)))
        for value in ["45.1234567", "7.7654321", "31.50", "45.2222222", "45.3,7.3", "45.4,7.4", "45.5555555", "7.6666666"] {
            XCTAssertFalse(out.contains(value), "\(value) is still in the file")
        }
        for value in ["12.5", "200", "keepme", "keep-too", "stays", "list-stays", "ExposureLatitude"] {
            XCTAssertTrue(out.contains(value), "\(value) was removed")
        }
    }
}

//
//  FileContentStampTests.swift
//  ShrikeCoreTests
//
//  A disk can give any date to a file.
//

import XCTest
@testable import ShrikeCore

final class FileContentStampTests: XCTestCase {
    func testAnyDateIsADate() {
        func stamp(_ seconds: Double) -> FileContentStamp { FileContentStamp(size: 1, modified: Date(timeIntervalSinceReferenceDate: seconds)) }
        for seconds in [Double.infinity, -.infinity, .nan, 1e300, -1e300, 9.3e12, -9.3e12, .greatestFiniteMagnitude] { _ = stamp(seconds) }
        XCTAssertEqual(stamp(1e300), stamp(.infinity))
        XCTAssertNotEqual(stamp(1e300), stamp(-1e300))
        XCTAssertNotEqual(stamp(-1e300), FileContentStamp(size: 1, modified: nil), "no date is another thing than a very old one")
        XCTAssertNotEqual(stamp(700_000_000), stamp(700_000_000.000_002))
        XCTAssertEqual(stamp(700_000_000.25), stamp(700_000_000.25))
    }
}

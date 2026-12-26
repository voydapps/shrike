//
//  RotateRefusalTextTests.swift
//  ShrikeUITests
//
//  A turn that failed and took the photo out of its folder must not be reported as "The file wasn't changed".
//

import XCTest
import ShrikeEdit
import ShrikeIO
@testable import ShrikeUI

final class RotateRefusalTextTests: XCTestCase {
    func testTheReasonOfTheFileWorkIsTold() {
        let url = URL(fileURLWithPath: "/p/a.jpg")
        XCTAssertEqual(RotateCopy.failed("a.jpg", error: FileOpsError.io(url, reason: "It is safe in Shrike's backups.")),
                       "Couldn't rotate “a.jpg”. It is safe in Shrike's backups.")
        XCTAssertEqual(RotateCopy.failed("a.jpg", error: LosslessRotateError.transformFailed(underlying: "x")),
                       "Couldn't rotate “a.jpg”. The file wasn't changed.")
    }
}

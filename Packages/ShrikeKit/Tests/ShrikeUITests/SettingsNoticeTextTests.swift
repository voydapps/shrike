//
//  SettingsNoticeTextTests.swift
//  ShrikeUITests
//
//  B-11 (spec 28 §17.4) and C-2 (§18.3): the Settings lines. Window-free.
//

import XCTest
@testable import ShrikeUI

@MainActor
final class SettingsNoticeTextTests: XCTestCase {

    private let tenGB: Int64 = 10 * 1024 * 1024 * 1024

    func testBackupUsageShowsTheLimit() {
        let limit = PreferencesByteFormat.string(fromBytes: tenGB)
        let used = PreferencesByteFormat.string(fromBytes: 111 * 1024 * 1024)
        XCTAssertEqual(EditingTab.usageLine(bytes: 111 * 1024 * 1024, limit: tenGB), "Backups use \(used) of \(limit).")
        XCTAssertEqual(EditingTab.usageLine(bytes: nil, limit: tenGB), "Backups use — of \(limit).")
        XCTAssertEqual(EditingTab.usageLine(bytes: nil, limit: 0), "Backups use —.")
    }

    func testSafetyCopiesAreToldApart() {
        XCTAssertNil(EditingTab.safetyLine(bytes: 0))
        let size = PreferencesByteFormat.string(fromBytes: 3_400_000_000)
        XCTAssertEqual(EditingTab.safetyLine(bytes: 3_400_000_000), "Safety copies of moved photos use \(size) more. Shrike keeps each one until it is sure that the photo arrived, or until you decide about it.")
    }

    func testHelpTextNamesTheLimit() {
        let limit = PreferencesByteFormat.string(fromBytes: tenGB)
        XCTAssertTrue(EditingTab.helpText(limit: tenGB).hasSuffix("can go after this period, or when backups use more than \(limit). Shrike removes them the first time it makes a backup after it is opened."))
        XCTAssertTrue(EditingTab.helpText(limit: 0).hasSuffix("can go after this period. Shrike removes them the first time it makes a backup after it is opened."))
    }

    func testOverLimitLine() {
        let limit = PreferencesByteFormat.string(fromBytes: tenGB)
        XCTAssertEqual(EditingTab.overLimitLine(limit: tenGB),
                       "Over the \(limit) limit. Shrike removes what it can the first time it makes a backup after it is opened. It keeps the backups of photos that still exist.")
        XCTAssertNil(EditingTab.overLimitLine(limit: 0))
    }

    func testThumbnailsNotSavedLine() {
        XCTAssertNil(ThumbnailsTab.notSavedLine(isPersistent: true))
        XCTAssertEqual(ThumbnailsTab.notSavedLine(isPersistent: false),
                       "Shrike can't save thumbnails on this Mac right now. Photos still show, but the grid is slower each time you open Shrike.")
    }
}

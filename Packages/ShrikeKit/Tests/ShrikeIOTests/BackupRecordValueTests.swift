//
//  BackupRecordValueTests.swift
//  ShrikeIOTests
//
//  `BackupRecord` is a class with a comparison written by hand. It must still
//  behave as a value: every field counts, also one that is added later, and the
//  file on the disk stays the same.
//

import XCTest
@testable import ShrikeCore
@testable import ShrikeIO

final class BackupRecordValueTests: XCTestCase {

    private let id = UUID(), day = Date(timeIntervalSince1970: 1_800_000_000)
    private var safety: BackupSafety { BackupSafety(photo: id, source: "/A/x.jpg", goal: "/B/x.jpg") }

    /// One record for each field, with only that field changed.
    private func variants() -> [(field: String, record: BackupRecord)] {
        func make(_ field: String = "") -> BackupRecord {
            func other(_ name: String) -> Bool { name == field }
            return BackupRecord(
                id: other("id") ? UUID() : id, originalPath: other("originalPath") ? "/y.jpg" : "/x.jpg", backupPath: other("backupPath") ? "/b/y" : "/b/x",
                createdAt: other("createdAt") ? day + 1 : day, reason: other("reason") ? .batch : .save, byteSize: other("byteSize") ? 2 : 1,
                checksum: other("checksum") ? "d" : "c", sequence: other("sequence") ? 1 : 0, writtenSize: other("writtenSize") ? 4 : 3,
                writtenModified: other("writtenModified") ? 6 : 5, detachedAt: other("detachedAt") ? nil : day, writtenChecksum: other("writtenChecksum") ? nil : "w",
                detachedFrom: other("detachedFrom") ? nil : "/z.jpg", heldFor: other("heldFor") ? nil : BackupHold(path: "/x.jpg", photo: id, stars: nil),
                safety: other("safety") ? nil : safety)
        }
        let fields = Mirror(reflecting: make()).children.compactMap(\.label)
        return [("", make())] + fields.map { ($0, make($0)) }
    }

    func testEveryFieldCounts() {
        let all = variants(), base = all[0].record
        XCTAssertEqual(all.count, 16, "a new field: compare it in ==, and change it here")
        XCTAssertEqual(base, variants()[0].record, "the same values in another object")
        XCTAssertEqual(base.hashValue, variants()[0].record.hashValue)
        for (field, record) in all.dropFirst() { XCTAssertNotEqual(record, base, field) }
    }

    func testTheFileOnTheDiskIsTheSame() throws {
        let record = variants()[0].record, encoder = JSONEncoder(), decoder = JSONDecoder()
        let data = try encoder.encode(record)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(Set(json.keys), ["id", "originalPath", "backupPath", "createdAt", "reason", "byteSize", "checksum", "sequence", "writtenSize",
                                        "writtenModified", "detachedAt", "detachedFrom", "writtenChecksum", "heldFor", "safety"])
        XCTAssertEqual(try decoder.decode(BackupRecord.self, from: data), record)
        // One of an early version, without the later fields.
        let old = #"{"id":"\#(id.uuidString)","originalPath":"/x.jpg","backupPath":"/b/x","createdAt":800000000,"reason":"save"}"#
        let read = try decoder.decode(BackupRecord.self, from: Data(old.utf8))
        XCTAssertNil(read.byteSize); XCTAssertNil(read.heldFor); XCTAssertNil(read.safety)
        XCTAssertEqual(read.reason, .save)
    }
}

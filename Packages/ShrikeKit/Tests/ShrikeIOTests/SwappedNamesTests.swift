//
//  SwappedNamesTests.swift
//  ShrikeIOTests
//
//  What the watcher makes of names that change hands in one batch. The events
//  are given by hand: no waiting for the system.
//

import XCTest
@testable import ShrikeIO

final class SwappedNamesTests: XCTestCase {
    private var tmp: IOTempDir!
    override func setUp() { super.setUp(); tmp = IOTempDir("Swapped") }
    override func tearDown() { tmp.cleanup(); super.tearDown() }

    /// Files 1, 2, … get the names `to`; one report. Then `later` reports.
    private func report(_ from: [String], _ to: [String], then delete: String? = nil) async throws -> [FolderChange] {
        let folder = tmp.url.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for name in from { try Data(name.utf8).write(to: folder.appendingPathComponent(name)) }
        // Real events never get a turn.
        let watcher = try FolderWatcher(folder: folder, options: .init(debounce: .seconds(600), maxLatency: .seconds(600)))
        for name in from { try FileManager.default.moveItem(at: folder.appendingPathComponent(name), to: folder.appendingPathComponent("." + name)) }
        for (name, new) in zip(from, to) { try FileManager.default.moveItem(at: folder.appendingPathComponent("." + name), to: folder.appendingPathComponent(new)) }
        watcher.reportForTesting(zip(from, to).enumerated().flatMap { i, pair in [(pair.0, UInt64(i + 1)), ("." + pair.0, UInt64(i + 1)), (pair.1, UInt64(i + 1))] })
        if let delete {
            try FileManager.default.removeItem(at: folder.appendingPathComponent(delete))
            watcher.reportForTesting([(delete, 99)])
        }
        watcher.stop()
        var all: [FolderChange] = []
        for await change in watcher.changes { all.append(change) }
        return all
    }
    private func names(_ urls: [URL]) -> [String] { Set(urls.map(\.lastPathComponent)).sorted() }

    /// Both files are there, so nothing was removed: both have changed.
    func testTwoFilesSwapTheirNames() async throws {
        let all = try await report(["a.jpg", "b.jpg"], ["b.jpg", "a.jpg"], then: "b.jpg")
        XCTAssertEqual(all.count, 2)
        XCTAssertEqual(names(all[0].removed), [])
        XCTAssertEqual(all[0].renamed, [])
        XCTAssertEqual(names(all[0].modified), ["a.jpg", "b.jpg"])
        XCTAssertEqual(names(try XCTUnwrap(all.last).removed), ["b.jpg"], "and it still knows both")
    }

    /// a → b → c → d.
    func testEveryNameMovesOn() async throws {
        let all = try await report(["a.jpg", "b.jpg", "c.jpg"], ["b.jpg", "c.jpg", "d.jpg"])
        XCTAssertEqual(names(all[0].removed), ["a.jpg"])
        XCTAssertEqual(names(all[0].modified), ["b.jpg", "c.jpg"])
        XCTAssertEqual(names(all[0].added), ["d.jpg"])
        XCTAssertEqual(all[0].renamed, [])
    }

    /// A save over the photo, and a plain rename: as before.
    func testReplaceAndRenameStayAsTheyWere() async throws {
        let replaced = try await report(["a.jpg", "b.jpg"], ["b.jpg", "b.jpg"].dropLast() + ["c.jpg"])
        XCTAssertEqual(names(replaced[0].removed), ["a.jpg"])
        let renamed = try await report(["a.jpg"], ["z.jpg"])
        XCTAssertEqual(renamed[0].renamed.map(\.to.lastPathComponent), ["z.jpg"])
        XCTAssertEqual(renamed[0].removed, [])
    }

    /// Only upper and lower case changed: one file with a new name, and the watcher knows it by that name from then on.
    func testAChangeOfCaseIsARename() async throws {
        for (old, new) in [("a.jpg", "A.JPG"), ("e\u{301}t\u{e9}.jpg", "\u{c9}t\u{e9}.jpg")] {
            let all = try await report([old], [new], then: new)
            XCTAssertEqual(all[0].renamed.map { [$0.from.lastPathComponent, $0.to.lastPathComponent] }, [[old, new]])
            XCTAssertEqual(all[0].added + all[0].removed + all[0].modified, [], new)
            XCTAssertEqual(all.count, 2)
            XCTAssertEqual(all.last?.removed.map(\.lastPathComponent), [new], "\(new) is deleted")
        }
    }

    /// The other way to write an accent is the same name for every list: the photo has changed at most, and is known.
    func testAnotherWayToWriteAnAccentIsNoNewPhoto() async throws {
        let all = try await report(["e\u{301}.jpg"], ["\u{e9}.jpg"], then: "\u{e9}.jpg")
        XCTAssertEqual(all.map { $0.added + $0.renamed.map(\.to) }, [[], []])
        XCTAssertEqual(all.map { names($0.removed) }, [[], ["\u{e9}.jpg"]])
    }

    /// A photo that also has a name in another folder is renamed like any other. Two names of one file in this folder
    /// are two photos for the user.
    func testHardLinks() async throws {
        let folder = try tmp.dir("links"), outside = try tmp.dir("outside"), a = folder.appendingPathComponent("a.jpg")
        try Data("photo".utf8).write(to: a)
        try FileManager.default.linkItem(at: a, to: outside.appendingPathComponent("same.jpg"))
        let watcher = try FolderWatcher(folder: folder, options: .init(debounce: .seconds(600), maxLatency: .seconds(600)))
        XCTAssertEqual(rename(a.path, folder.appendingPathComponent("A.JPG").path), 0)
        watcher.reportForTesting([("a.jpg", 1), ("A.JPG", 1)])
        try FileManager.default.linkItem(at: folder.appendingPathComponent("A.JPG"), to: folder.appendingPathComponent("b.jpg"))
        watcher.reportForTesting([("A.JPG", 1), ("b.jpg", 1)])
        watcher.stop()
        var all: [FolderChange] = []
        for await change in watcher.changes { all.append(change) }
        XCTAssertEqual(all.map { $0.renamed.map(\.to.lastPathComponent) }, [["A.JPG"], []])
        XCTAssertEqual(all.map { $0.added.map(\.lastPathComponent) }, [[], ["b.jpg"]])
    }
}

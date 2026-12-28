//
//  TestDataIsolationTests.swift
//  ShrikeUITests
//
//  Guard: under XCTest, the default storage paths and the backup store
//  must never point into the user's `~/Library`. Before this guard the
//  suite filled the real Recent Folders list with temp test folders.
//

import XCTest
@testable import ShrikeCore
import ShrikeIO
@testable import ShrikeUI

final class TestDataIsolationTests: XCTestCase {

    private let userLibrary = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library", isDirectory: true)
        .standardizedFileURL.path + "/"

    private func assertOutsideUserLibrary(
        _ url: URL, _ label: String, file: StaticString = #filePath, line: UInt = #line
    ) {
        let path = url.standardizedFileURL.path
        XCTAssertFalse(path.hasPrefix(userLibrary),
                       "\(label) points into ~/Library: \(path)", file: file, line: line)
        XCTAssertTrue(path.hasPrefix(ShrikeDataPaths.testRoot.standardizedFileURL.path + "/"),
                      "\(label) is not under the per-process test root: \(path)",
                      file: file, line: line)
    }

    func test_xctestIsDetected() {
        XCTAssertTrue(ShrikeDataPaths.isRunningTests)
        XCTAssertTrue(ShrikeDataPaths.testRoot.lastPathComponent
            .hasPrefix("shrike-tests-\(ProcessInfo.processInfo.processIdentifier)"))
    }

    func test_dataPaths_underTests_stayOutOfUserLibrary() {
        assertOutsideUserLibrary(ShrikeDataPaths.applicationSupport, "Application Support")
        assertOutsideUserLibrary(ShrikeDataPaths.caches, "Caches")
        assertOutsideUserLibrary(BackupStore.defaultRoot, "BackupStore.defaultRoot")
        assertOutsideUserLibrary(BackupStore.shared.root, "BackupStore.shared")
    }

    func test_defaultFactoryFallbackPaths_arePrivateWithoutOpeningThem() {
        let paths = ShrikeServices.StoragePaths.defaults
        assertOutsideUserLibrary(paths.metadataFallback, "metadata fallback")
        assertOutsideUserLibrary(paths.thumbnailFallback, "thumbnail fallback")
        XCTAssertEqual(paths.metadataFallback.lastPathComponent, "shrike-metadata-fallback.sqlite")
        XCTAssertEqual(paths.thumbnailFallback.lastPathComponent, "shrike-thumbs-fallback")
        let support = ShrikeDataPaths.applicationSupport.standardizedFileURL.path + "/"
        let caches = ShrikeDataPaths.caches.standardizedFileURL.path + "/"
        for url in [paths.metadataFallback, paths.thumbnailFallback] {
            XCTAssertFalse(url.standardizedFileURL.path.hasPrefix(support))
            XCTAssertFalse(url.standardizedFileURL.path.hasPrefix(caches))
        }
    }

    /// OwnServices.swift: a declaration of this target goes before the product's, in both spellings.
    func test_makeDefault_inThisTarget_givesEachCallItsOwnDatabaseAndCache() async throws {
        let all: [ShrikeServices] = [ShrikeServices.makeDefault(), .makeDefault()]
        let scratch = TestScratch.directory.standardizedFileURL.path + "/"
        var places: Set<String> = []
        for services in all {
            XCTAssertTrue(services.metadataStore.isPersistent)
            let database = try XCTUnwrap(services.metadataStore.persistenceStatus.primaryURL)
            for url in [database, await services.thumbnailCache.diskDirectory] {
                XCTAssertTrue(url.standardizedFileURL.path.hasPrefix(scratch), url.path)
                XCTAssertTrue(FileManager.default.fileExists(atPath: url.path), url.path)
                places.insert(url.standardizedFileURL.path)
            }
        }
        XCTAssertEqual(places.count, 4, "two databases and two caches: \(places)")
    }

    func test_defaultPaths_underTests_openDatabaseAndCacheInTestRoot() async throws {
        // The product's own `makeDefault()` is this one line.
        let services = ShrikeServices.makeDefault(storagePaths: .defaults)

        let thumbs = await services.thumbnailCache.diskDirectory
        assertOutsideUserLibrary(thumbs, "thumbnail cache")

        // The primary DB opened (not the temp fallback), and it lives in
        // the test root.
        XCTAssertTrue(services.metadataStore.isPersistent)
        let db = ShrikeDataPaths.applicationSupport.appendingPathComponent("metadata.sqlite")
        assertOutsideUserLibrary(db, "metadata DB")
        XCTAssertTrue(FileManager.default.fileExists(atPath: db.path),
                      "the default services did not open their DB at \(db.path)")

        // A rating written through the default services lands in the test DB
        // (read back through a second store on the same file).
        let marker = URL(fileURLWithPath: "/shrike-isolation-marker-\(UUID().uuidString).jpg")
        try await services.metadataStore.setRating(3, for: marker)
        await services.metadataStore.waitForProof()      // the second store opens the same database
        let reopened = try MetadataStore(databaseURL: db)
        let stored = try await reopened.rating(for: marker)
        XCTAssertEqual(stored, 3)
    }
}

//
//  OwnServices.swift
//  ShrikeUITests
//
//  Rule: every `ShrikeServices.makeDefault()` in this target has a database
//  and a thumbnail cache of its own.
//
//  The app calls the product's `makeDefault()` once. The tests call it some
//  hundred times in one process, and all those stores were on one database
//  file. A store still writes in the background after its window closed or its
//  test ended, and SQLite then refuses every other connection to the file
//  ("database is locked"). This one has the same name, and a declaration of the
//  test target goes before one of an imported module.
//
//  Windows that must see each other's ratings take one services object. The
//  real default paths are `makeDefault(storagePaths: .defaults)`.
//

import Foundation
@testable import ShrikeUI

extension ShrikeServices {
    static func makeDefault() -> ShrikeServices {
        // Not in the folder of the test: a closed window can still be reading when that is deleted.
        // `TestScratch` goes when the process ends.
        let own = TestScratch.directory.appendingPathComponent("services-\(UUID().uuidString)", isDirectory: true)
        return makeDefault(storagePaths: StoragePaths(applicationSupport: own, caches: own, fallbackDirectory: own))
    }
}

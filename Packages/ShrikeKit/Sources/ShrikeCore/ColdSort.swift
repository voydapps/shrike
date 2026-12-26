//
//  ColdSort.swift
//  ShrikeCore
//
//  `sorted(by:)` compiles a full copy of the sort (about 3 KB on each
//  processor type) into the app for every element type it is used with.
//  `coldSorted` runs the one copy that macOS already has: the same
//  algorithm and the same order, only a little slower per comparison.
//  Use it for short lists sorted now and then; folder listings and the
//  Browser's sort keep `sorted(by:)`.
//

public extension Sequence {
    @inline(never)
    func coldSorted(by areInIncreasingOrder: (Element, Element) throws -> Bool) rethrows -> [Element] {
        try sorted(by: areInIncreasingOrder)
    }
}

public extension Sequence where Element: Comparable {
    @inline(never)
    func coldSorted() -> [Element] { sorted() }
}

//
//  DisplayedItem.swift
//  ShrikeUI
//
//  The item a window actually shows. Every file
//  action reads this — never an index that may have moved on since the
//  pixels were painted.
//

import Foundation
import os
import ShrikeCore
import ShrikeIO

public struct DisplayedItem: Equatable, Sendable {
    /// Primary URL + companions (RAW, sidecars, Live Photo movie).
    public let group: ImageGroup
    /// Index in the window's list at paint time.
    public let listIndex: Int
    /// List generation at paint time (bumps on every list mutation).
    public let generation: UInt64
    /// The file on screen: the primary, or the group's RAW while the view
    /// is switched to it. Rate / flag / trash / move act on the
    /// group; Reveal, Copy Path and Open With act on this file.
    public let shownURL: URL

    public init(group: ImageGroup, listIndex: Int, generation: UInt64, shownURL: URL? = nil) {
        self.group = group
        self.listIndex = listIndex
        self.generation = generation
        self.shownURL = shownURL ?? group.primary
    }

    /// The RAW companion is on screen instead of the primary.
    public var isRAWShown: Bool { shownURL != group.primary }
}

/// A window's list of groups plus a generation counter that bumps on
/// every mutation, so a stale index can be told apart from a fresh one.
public struct GroupList: Sendable, Equatable {
    public private(set) var groups: [ImageGroup]
    public private(set) var generation: UInt64 = 0

    /// Path → index map, built on the first `index(of:)` after a change.
    /// Every mutation gives the list a fresh box, so copies of the list
    /// never share one.
    private final class LookupBox: Sendable {
        let state: OSAllocatedUnfairLock<GroupLookup?>
        init(_ lookup: GroupLookup? = nil) { state = OSAllocatedUnfairLock(initialState: lookup) }
    }
    private var lookupBox = LookupBox()

    public init(_ groups: [ImageGroup] = []) {
        self.groups = groups
    }

    public static func == (lhs: GroupList, rhs: GroupList) -> Bool {
        lhs.generation == rhs.generation && lhs.groups == rhs.groups
    }

    public var count: Int { groups.count }
    public var isEmpty: Bool { groups.isEmpty }

    public subscript(index: Int) -> ImageGroup? {
        groups.indices.contains(index) ? groups[index] : nil
    }

    public mutating func replace(with groups: [ImageGroup]) {
        self.groups = groups
        generation &+= 1
        lookupBox = LookupBox()
    }

    /// Swaps the group at `index` (rename: the item keeps its place).
    public mutating func replace(at index: Int, with group: ImageGroup) {
        guard groups.indices.contains(index) else { return }
        let old = groups[index]
        groups[index] = group
        generation &+= 1
        // Keep a built map up to date (renames come in bursts).
        var carried = lookupBox.state.withLock { $0 }
        carried?.replace(at: index, old: old, new: group)
        lookupBox = LookupBox(carried)
    }

    /// Removes the groups whose primary is in `primaries`; returns the
    /// removed groups with their old indices (ascending).
    @discardableResult
    public mutating func remove(primaries: Set<URL>) -> [RemovedGroup] {
        var removed: [RemovedGroup] = []
        var kept: [ImageGroup] = []
        kept.reserveCapacity(groups.count)
        for (i, g) in groups.enumerated() {
            if primaries.contains(g.primary) {
                removed.append(RemovedGroup(index: i, group: g))
            } else {
                kept.append(g)
            }
        }
        guard !removed.isEmpty else { return [] }
        groups = kept
        generation &+= 1
        lookupBox = LookupBox()
        return removed
    }

    /// Re-inserts groups at their old indices (clamped), lowest first.
    public mutating func insert(_ entries: [RemovedGroup]) {
        guard !entries.isEmpty else { return }
        for entry in entries.coldSorted(by: { $0.index < $1.index }) {
            groups.insert(entry.group, at: min(max(0, entry.index), groups.count))
        }
        generation &+= 1
        lookupBox = LookupBox()
    }

    /// Index of the group holding `url` (primary or companion), compared
    /// by `standardizedFileURL.resolvingSymlinksInPath()`.
    public func index(of url: URL) -> Int? {
        lookupBox.state.withLock { lookup in
            if lookup == nil { lookup = GroupLookup(groups) }
            return lookup?.index(of: url, in: groups)
        }
    }

    /// Index of the photo `url`. Nil also when a group only holds it as its RAW: what is done
    /// to that group is done to another photo, too.
    func place(of url: URL) -> Int? {
        index(of: url).flatMap { groups[$0].primary.lastPathComponent == url.lastPathComponent ? $0 : nil }
    }

    static func canonical(_ url: URL) -> String {
        url.standardizedFileURL.resolvingSymlinksInPath().path
    }
}

/// A group taken out of a list, with the index it had.
public struct RemovedGroup: Sendable, Equatable {
    public let index: Int
    public let group: ImageGroup
    public init(index: Int, group: ImageGroup) {
        self.index = index
        self.group = group
    }
}

public extension ImageGroup {
    /// "DSC_0042.jpg" — the primary's file name (a RAW companion is not named).
    var displayName: String { primary.lastPathComponent }

    /// Where the photo is when it is renamed to `stem`.
    internal func named(_ stem: String) -> URL {
        primary.deletingLastPathComponent().appendingPathComponent(stem).appendingPathExtension(primary.pathExtension)
    }

    /// The same photo with those of its other files that `isKept` names.
    internal func keeping(_ isKept: (URL) -> Bool) -> ImageGroup {
        ImageGroup(primary: primary, companions: companions.filter { isKept($0.url) }, primaryIsRAW: primaryIsRAW)
    }
}

//
//  FileOps+ShownNames.swift
//  ShrikeIO
//
//  On an SMB disk a name that Shrike has just deleted can look taken for about 30 seconds: `lstat` finds it, opening
//  it says "no such file", and nothing can be put there. Such a name is never treated as free, for that the disk
//  must say so itself. It is only not called a photo, and where nobody else has to wait, Shrike waits for it.
//

import Foundation
import os

extension FileOps {

    /// How many half seconds an Undo waits for such a name. A test changes it.
    nonisolated(unsafe) static var shownNameTurns = 70

    #if DEBUG
    /// Test seam: answers instead of the disk.
    static let leftoverForTesting = OSAllocatedUnfairLock<(@Sendable (URL) -> Bool)?>(initialState: nil)
    #endif

    static func isLeftover(_ url: URL) -> Bool {
        #if DEBUG
        if let answer = leftoverForTesting.withLock({ $0 }) { return answer(url) }
        #endif
        return isLeftover(url, onNetwork: isOnNetwork) { open($0, O_RDONLY | O_NOFOLLOW | O_NONBLOCK) }
    }

    /// Only for a path that Shrike took a file away from. A file that can't be read, or a link to nothing, is there.
    static func isLeftover(_ url: URL, onNetwork: (URL) -> Bool, opening: (String) -> Int32) -> Bool {
        guard exists(url), onNetwork(url.deletingLastPathComponent()) else { return false }
        let fd = opening(url.path)
        guard fd >= 0 else { return errno == ENOENT }
        close(fd)
        return false
    }

    /// Nothing is at `url`: the system says that there is no such name, or it is only a leftover. Any other answer, from
    /// a folder that can't be read for example, is no "gone". It never allows a delete: for that see `isProven`.
    static func isAway(_ url: URL) -> Bool {
        var st = stat()
        return lstat(url.path, &st) == 0 ? isLeftover(url) : errno == ENOENT || errno == ENOTDIR
    }

    /// Why nothing was found at `url`.
    static func notThere(_ url: URL) -> FileOpsError {
        isAway(url) ? .notFound(url)
            : .io(url, reason: "The folder “\(url.deletingLastPathComponent().lastPathComponent)” can't be read, so nothing was changed.")
    }

    /// A clear yes: the file is there and can be read. Asked before another file is deleted because this one exists;
    /// every other answer keeps both. A file that is only in iCloud is not read, which would download it.
    package static func isProven(_ url: URL) -> Bool {
        #if DEBUG
        if leftoverForTesting.withLock({ $0 })?(url) == true { return false }
        #endif
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { return errno == ELOOP && SymbolicLink.isLink(url) }
        defer { close(fd) }
        var st = stat(), byte: UInt8 = 0
        return fstat(fd, &st) == 0 && (st.st_flags & UInt32(SF_DATALESS) != 0 || read(fd, &byte, 1) >= 0)
    }

    static func stillShown(_ url: URL, _ then: String) -> FileOpsError {
        .io(url, reason: "The disk still shows the old name\(then)")
    }
    static let tryAgain = ". Try again in a minute."
    /// The old photo is held then.
    static let useKeptPhotos = ". In a minute you can put the old photo back with Kept Photos."

    /// Before an Undo moves files back: waits, outside the gate, until none of their old names is a leftover.
    /// `turns`: what is left for this Undo, however many photos it has.
    static func waitForNames(_ urls: [URL], _ turns: inout Int) async throws {
        while let url = urls.first(where: isLeftover) {
            if Task.isCancelled || turns <= 0 {
                throw stillShown(url, ", so “\(url.lastPathComponent)” was not moved back. In a minute you can move it back yourself.")
            }
            turns -= 1
            try? await Task.sleep(nanoseconds: 500_000_000)
        }
    }

    // MARK: Seams

    #if DEBUG
    /// Test seams.
    static let isOnNetworkForTesting = OSAllocatedUnfairLock<Bool?>(initialState: nil)
    static let moveForTesting = OSAllocatedUnfairLock<(@Sendable (URL, URL) throws -> Void)?>(initialState: nil)
    static let replaceForTesting = OSAllocatedUnfairLock<(@Sendable (URL, URL) throws -> Void)?>(initialState: nil)
    #endif

    /// Puts `new`, a hidden file next to it, in the place of `url`.
    package static func replace(_ url: URL, with new: URL) throws {
        #if DEBUG
        if let replace = replaceForTesting.withLock({ $0 }) { return try replace(url, new) }
        #endif
        _ = try FileManager.default.replaceItemAt(url, withItemAt: new)
    }
}

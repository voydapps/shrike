//
//  FileOps+Locks.swift
//  ShrikeIO
//
//  "Locked" in the Finder's Get Info; the protect button of many cameras sets the same mark on the card. It is a
//  part of the file: every copy has it too, and a file that has it can be neither renamed nor deleted, nor get
//  attributes. Shrike takes it off its own copies while it works on them, never off a file of the user.
//

import Foundation
import ShrikeCore

extension FileOps {

    private static let lockFlags = UInt32(UF_IMMUTABLE | UF_APPEND)

    /// 0: not locked.
    static func lock(of url: URL) -> UInt32 {
        var st = stat()
        return lstat(url.path, &st) == 0 ? st.st_flags & lockFlags : 0
    }

    /// Only for a copy that Shrike made.
    static func unlock(own url: URL) {
        var st = stat()
        guard lstat(url.path, &st) == 0, st.st_flags & lockFlags != 0 else { return }
        _ = lchflags(url.path, st.st_flags & ~lockFlags)
    }

    /// `lock` 0 changes nothing: it never takes a lock off.
    static func relock(_ url: URL, _ lock: UInt32) {
        var st = stat()
        guard lock != 0, lstat(url.path, &st) == 0 else { return }
        _ = lchflags(url.path, st.st_flags | lock)
    }

    /// For a hidden file that Shrike made. The lock of any other file stays.
    static func removeOwn(_ url: URL) {
        let name = url.lastPathComponent
        if name.hasPrefix("."), TemporaryFileSweeper.isOwn(name) { unlock(own: url) }
        try? FileManager.default.removeItem(at: url)
    }

    /// nil: not locked.
    static func lockedError(_ url: URL) -> FileOpsError? {
        lock(of: url) == 0 ? nil : .io(url, reason: "“\(url.lastPathComponent)” is locked. Unlock it in the Finder first (File > Get Info).")
    }

    /// Some network disks say "name too long" for names of 254 and 255 bytes and rename the file all the same.
    static let longestOnNetwork = 253
    static func isTooLongThere(_ url: URL) -> Bool {
        NameLength.isTooLong(url.lastPathComponent, limit: longestOnNetwork) && isOnNetwork(url.deletingLastPathComponent())
    }

    /// Before anything is touched: the photo at `url` is going to be moved, replaced or deleted, and that will work.
    /// Or `url` is a new name, and Shrike can change the photo there later.
    package static func checkCanChange(_ url: URL) throws(FileOpsError) {
        if let error = lockedError(url) { throw error }
        guard isTooLongThere(url) else { return }
        throw .io(url, reason: exists(url) ? "The name is too long to change the photo safely on a network disk. Rename it to a shorter name first."
            : "This name is too long for a network disk. Choose a shorter one.")
    }

    /// Undo of a copy: takes off the lock that came along from the original, when `url` still is that copy.
    /// Returns it, for a copy that can't be removed.
    static func unlockCopy(_ url: URL, of item: FileOpReceipt.Item) -> UInt32 {
        let lock = lock(of: url)
        guard lock != 0, item.locked.contains(url), item.stamps[url] == FileStamp(of: url) else { return 0 }
        unlock(own: url)
        return lock
    }
}

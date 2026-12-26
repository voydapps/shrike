//
//  FileContent.swift
//  ShrikeIO
//
//  The same content, every byte. The quick checksum of `BackupStore` reads only the ends of a file, which
//  is enough to notice a broken copy or another photo, but not to give up the only copy of a photo.
//

import Foundation
import os

package enum FileContent {

    private struct Look: Equatable {
        let size: off_t, seconds: Int, nanoseconds: Int
    }

    private static func regular(_ url: URL) -> stat? {
        var st = stat()
        guard lstat(url.path, &st) == 0, st.st_mode & S_IFMT == S_IFREG else { return nil }
        return st
    }
    private static func look(_ st: stat) -> Look {
        Look(size: st.st_size, seconds: Int(st.st_mtimespec.tv_sec), nanoseconds: Int(st.st_mtimespec.tv_nsec))
    }

    /// Both are regular files and every byte is the same, and neither changed while it was read. False when
    /// that can't be found out: a file can't be read, or it is only in iCloud (reading would download it).
    /// Reads both files completely, in pieces (a mapped file would crash the app when its disk goes away).
    /// `goOn` hears how many bytes were compared; when it says false the comparison ends (and says false).
    /// `isCut`: asks instead whether `a` is shorter and has the same bytes as far as it goes.
    package static func isSame(_ a: URL, _ b: URL, isCut: Bool = false, goOn: ((Int64) -> Bool)? = nil) -> Bool {
        guard let sa = regular(a), let sb = regular(b), isCut ? sa.st_size < sb.st_size : sa.st_size == sb.st_size,
              (sa.st_flags | sb.st_flags) & UInt32(SF_DATALESS) == 0 else { return false }
        let fa = open(a.path, O_RDONLY), fb = open(b.path, O_RDONLY)
        defer { if fa >= 0 { close(fa) }; if fb >= 0 { close(fb) } }
        guard fa >= 0, fb >= 0 else { return false }
        let size = 1 << 20
        let ba = UnsafeMutableRawPointer.allocate(byteCount: size, alignment: 16)
        let bb = UnsafeMutableRawPointer.allocate(byteCount: size, alignment: 16)
        defer { ba.deallocate(); bb.deallocate() }
        var total: off_t = 0
        while true {
            guard let na = fill(fa, ba, size), let nb = fill(fb, bb, size), na == nb || (isCut && na < nb), memcmp(ba, bb, na) == 0 else { return false }
            total += off_t(na)
            if let goOn, !goOn(Int64(total)) { return false }
            if na < size { break }
        }
        guard total == sa.st_size, let ea = regular(a), let eb = regular(b) else { return false }
        return look(ea) == look(sa) && look(eb) == look(sb)
    }

    /// Copies a file like `FileManager.copyItem`, with its dates and attributes. `goOn` hears how many bytes are
    /// copied; when it says false the copy ends with ECANCELED. The caller removes what is there then.
    static func copy(_ from: URL, _ to: URL, goOn: (Int64) -> Bool) throws {
        try withoutActuallyEscaping(goOn) { goOn in
            var goOn = goOn
            try withUnsafeMutablePointer(to: &goOn) { context in
                let state = copyfile_state_alloc()
                defer { copyfile_state_free(state) }
                let heard: copyfile_callback_t = { what, stage, state, _, _, context in
                    guard what == COPYFILE_COPY_DATA, stage == COPYFILE_PROGRESS, let context else { return COPYFILE_CONTINUE }
                    var done: off_t = 0
                    copyfile_state_get(state, UInt32(COPYFILE_STATE_COPIED), &done)
                    return context.assumingMemoryBound(to: ((Int64) -> Bool).self).pointee(Int64(done)) ? COPYFILE_CONTINUE : COPYFILE_QUIT
                }
                copyfile_state_set(state, UInt32(COPYFILE_STATE_STATUS_CB), unsafeBitCast(heard, to: UnsafeRawPointer.self))
                copyfile_state_set(state, UInt32(COPYFILE_STATE_STATUS_CTX), context)
                guard copyfile(from.path, to.path, state, copyfile_flags_t(COPYFILE_ALL | COPYFILE_EXCL | COPYFILE_NOFOLLOW)) == 0 else {
                    throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
                }
            }
        }
    }

    /// Reads until `size` bytes or the end of the file. Nil on an error.
    private static func fill(_ fd: Int32, _ buffer: UnsafeMutableRawPointer, _ size: Int) -> Int? {
        var done = 0
        while done < size {
            let n = read(fd, buffer + done, size - done)
            if n < 0 { if errno == EINTR { continue }; return nil }
            if n == 0 { break }
            done += n
        }
        return done
    }

    /// `file` may be deleted: `other` is another file with exactly its content. For the case that a file's
    /// number or date is not what it was, which some network disks change on their own. When in doubt: no.
    ///
    /// The same content alone would be a trap: one folder can be reached through two paths, and then
    /// `other` is `file` itself. So a hidden file made next to `file` must not show up next to `other`.
    /// Everything here is synchronous: the caller deletes with nothing awaited in between.
    package static func isSpare(_ file: URL, copyOf other: URL) -> Bool {
        guard let a = regular(file), let b = regular(other), !(a.st_dev == b.st_dev && a.st_ino == b.st_ino),
              a.st_size == b.st_size, areInDifferentFolders(file, other) else { return false }
        return isSame(file, other)
    }

    /// Folders where a check file could be made and not removed again: not asked a second time.
    private static let keepsFiles = OSAllocatedUnfairLock(initialState: Set<String>())

    static func areInDifferentFolders(_ file: URL, _ other: URL) -> Bool {
        let here = file.deletingLastPathComponent(), there = other.deletingLastPathComponent()
        // Only where the check file can be removed again.
        guard access(here.path, W_OK | _RMFILE_OK) == 0, !keepsFiles.withLock({ $0.contains(here.path) }) else { return false }
        let name = TemporaryFileSweeper.hiddenTempName(for: "check", marker: "shriketransfer")
        let probe = here.appendingPathComponent(name)
        let fd = open(probe.path, O_CREAT | O_EXCL | O_WRONLY, 0o600)
        guard fd >= 0 else { return false }
        close(fd)
        var st = stat()
        // Only "no such file" says that it is not there: a time-out or a folder that can't be read says nothing.
        let isThere = lstat(there.appendingPathComponent(name).path, &st) == 0 || errno != ENOENT
        guard unlink(probe.path) == 0 else {
            keepsFiles.withLock { _ = $0.insert(here.path) }
            return false
        }
        return FileOps.isDirectory(there) && !isThere
    }
}

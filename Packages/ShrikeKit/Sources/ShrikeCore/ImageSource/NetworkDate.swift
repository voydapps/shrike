//
//  NetworkDate.swift
//  ShrikeCore
//
//  A photo that another program has just written to a network disk gets a new
//  date when it is opened for the first time, even 20 seconds later. A date
//  that was read before that first opening is the wrong one, and the photo
//  would look changed. So it is opened once, and then asked. Who listed the
//  photo before that has the old date: `takeMoved` says which date became which.
//

import Foundation
import os

public enum NetworkDate {

#if DEBUG
    /// Test seam: called instead, for every file, when a date is about to be read.
    public nonisolated(unsafe) static var settleForTesting: (@Sendable (URL) -> Void)?
#endif

    public typealias Moved = (key: String, before: FileContentStamp, after: FileContentStamp)
    private static let moved = OSAllocatedUnfairLock<[Moved]>(initialState: [])

    /// The dates that moved while Shrike itself opened the photo, oldest first. Each is given once.
    public static func takeMoved() -> [Moved] {
        moved.withLock { let all = $0; $0 = []; return all }
    }

    /// Call it right before a file is read, and before its date or number is
    /// asked. Does nothing on the Mac's own disks, and never makes iCloud
    /// load a photo. Asks the disk: off the main thread. True: on a network disk.
    @discardableResult
    public static func settle(_ url: URL) -> Bool {
        var disk = statfs(), file = stat(), isTest = false
#if DEBUG
        isTest = settleForTesting != nil
#endif
        guard isTest || statfs(url.path, &disk) == 0 && disk.f_flags & UInt32(MNT_LOCAL) == 0 else { return false }
        guard stat(url.path, &file) == 0, file.st_flags & UInt32(SF_DATALESS) == 0 else { return true }
        let before = FileContentStamp.read(url)
#if DEBUG
        settleForTesting?(url)
#endif
        let opened = open(url.path, O_RDONLY | O_NONBLOCK)
        if opened >= 0 { close(opened) }
        if let before, let after = FileContentStamp.read(url), before != after, before.size == after.size {
            let key = CanonicalPath.fold(url.resolvingSymlinksInPath().path)
            moved.withLock { if $0.count > 20_000 { $0.removeFirst(10_000) }; $0.append((key, before, after)) }
        }
        return true
    }
}

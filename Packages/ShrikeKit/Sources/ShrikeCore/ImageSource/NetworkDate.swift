//
//  NetworkDate.swift
//  ShrikeCore
//
//  A photo that another program has just written to a network disk gets a new
//  date when it is opened for the first time, even 20 seconds later. A date
//  that was read before that first opening is the wrong one, and the photo
//  would look changed. So it is opened once, and then asked.
//

import Foundation

public enum NetworkDate {

#if DEBUG
    /// Test seam: called instead, for every file, when a date is about to be read.
    public nonisolated(unsafe) static var settleForTesting: (@Sendable (URL) -> Void)?
#endif

    /// Call it right before reading the date or number of a file whose content
    /// is read next. Does nothing on the Mac's own disks, and never makes iCloud
    /// load a photo. Asks the disk: off the main thread.
    public static func settle(_ url: URL) {
#if DEBUG
        if let settleForTesting { return settleForTesting(url) }
#endif
        var disk = statfs(), file = stat()
        guard statfs(url.path, &disk) == 0, disk.f_flags & UInt32(MNT_LOCAL) == 0,
              stat(url.path, &file) == 0, file.st_flags & UInt32(SF_DATALESS) == 0 else { return }
        let opened = open(url.path, O_RDONLY | O_NONBLOCK)
        if opened >= 0 { close(opened) }
    }
}

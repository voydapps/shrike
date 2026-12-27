//
//  ReadMoment.swift
//  ShrikeCore
//
//  When a file was read or began to move, only to tell what came first. A
//  plain number: the system's own clock type has a size the compiler does not
//  know, and every type that holds one costs much more code.
//

import Darwin
import Foundation

public struct ReadMoment: Sendable, Comparable {
    private let nanoseconds: UInt64

    /// Never goes back, and goes on while the Mac sleeps.
    public static var now: ReadMoment { ReadMoment(nanoseconds: clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW)) }

    public static func < (a: ReadMoment, b: ReadMoment) -> Bool { a.nanoseconds < b.nanoseconds }
}

/// Which content of a file a picture was read from: the moment, and the file's
/// size and date just before. A file with another stamp now is not the one of
/// the picture any more, whoever changed it and whether it was reported or not.
public struct FileRead: Sendable, Equatable {
    public let moment: ReadMoment
    public private(set) var stamp: FileContentStamp?
    /// The disk's number of the file, 0: not known. An app that writes into the file
    /// keeps it; another file at the name has another one. Not on a network disk: there
    /// the number can belong to the name.
    public private(set) var number: UInt64 = 0

    /// Asks the disk: not on the main thread, and right before the file is read.
    public init(_ url: URL?) {
        moment = .now
        guard let url else { return }
        let isOnNetwork = NetworkDate.settle(url)
        stamp = FileContentStamp.read(url)
        var file = stat()
        if !isOnNetwork, lstat(url.path, &file) == 0 { number = UInt64(file.st_ino) }
    }

    /// The same picture, after the window that shows it has turned the file.
    public func turned(_ now: FileRead) -> FileRead {
        var read = self
        read.stamp = now.stamp
        read.number = now.number
        return read
    }

    /// Not from a file, or not known.
    public static var now: FileRead { FileRead(nil) }
}

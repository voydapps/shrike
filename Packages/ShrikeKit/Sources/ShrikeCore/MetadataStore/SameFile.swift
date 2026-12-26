//
//  SameFile.swift
//  ShrikeCore
//
//  Is a stored rating still about the file at its path? A camera reuses
//  names after a card is formatted. But an edit in another app, a restore or a
//  move between disks changes size, dates and file number too, and a tool that
//  corrects the camera clock changes the capture time as well, so none of those
//  proves anything alone. When in doubt the rating stays: a wrong star is a
//  smaller fault than a lost one.
//

import Foundation
import GRDB
import ImageIO

/// One row of `file_metadata` or `set_aside` (the same columns).
struct StoredRecord: Sendable {
    let path: String
    var rating: Int
    var flagged: Bool
    let size: Int64
    let mtime: Double
    let created: Double?
    /// What the camera wrote, read when the file had the modification date
    /// `proofMtime`. An older Shrike updates the date and not the proof, so a
    /// proof for another date does not count.
    let camera: CameraFacts
    let proofMtime: Double?
    /// When it was written or put aside. Only filled in where two rows are compared.
    let updatedAt: Double

    static let columns = "path, rating, flagged, size, mtime, created, captured, exposure, proof_mtime"

    /// By position in `columns`: looking up names costs more than the query.
    init(_ row: Row, updatedAt: Double = 0) {
        self.updatedAt = updatedAt
        path = row[0]
        rating = row[1]
        flagged = (row[2] as Int) != 0
        size = row[3]
        mtime = row[4]
        created = row[5]
        camera = CameraFacts(captured: row[6], exposure: row[7])
        proofMtime = row[8]
    }

    var record: FileRecord { FileRecord(rating: rating, flagged: flagged) }

    var hasProof: Bool { proofMtime.map { abs($0 - mtime) < 0.001 } ?? false }

    /// Written by `willArrive` for a photo that was on its way when Shrike ended. In `proof_mtime`, where no real
    /// date is negative.
    static let noteMark = -1.0
    var isNote: Bool { proofMtime == Self.noteMark }

    /// Same size and date. `slack` 2 s covers disks that round dates (FAT).
    func describes(_ file: FileNow, slack: Double = 0.001) -> Bool {
        size != 0 && size == file.size && abs(mtime - file.mtime) <= slack
    }

    /// Known, and the same.
    func isCreated(with file: FileNow) -> Bool { created.map { abs($0 - file.created) < 0.001 } ?? false }

    /// Made at the same instant: a safe save keeps the creation date to a tenth of a microsecond, on most disks.
    /// `isCreated` is too kind where the answer lets a file have the stars: a program writes many files in a millisecond.
    func isBorn(with file: FileNow) -> Bool { created.map { abs($0 - file.created) < 0.000_001 } ?? false }

    /// `file` is the photo with other bytes: made at the same instant, and its camera date, where both have one, agrees.
    /// (A disk with coarse dates gives many files one instant.)
    func isSaved(as file: FileNow) -> Bool {
        guard isBorn(with: file) else { return false }
        guard let was = camera.captured, let now = file.readCamera()?.captured else { return true }
        return was == now
    }

    /// Worth opening `file` for: it could be proved to be another photo.
    /// A safe save keeps the creation date, a new photo does not.
    func mayBeOther(than file: FileNow) -> Bool {
        guard hasProof, camera.captured != nil, camera.exposure != nil,
              abs(mtime - file.mtime) >= 0.001 else { return false }
        return created.map { abs($0 - file.created) >= 0.001 } ?? true
    }

    /// True only when `file` is provably another photo than the rated one:
    /// another capture time, another exposure, AND a file date that is its own
    /// capture time. A tool that shifts the time leaves the exposure alone, and
    /// one that fills in the data of a scanned film leaves a file date of now.
    func isOther(than file: FileNow, _ now: CameraFacts) -> Bool {
        guard mayBeOther(than: file), let was = camera.captured, let taken = now.captured, was != taken else {
            return false
        }
        return camera.exposureDiffers(from: now) && now.isFresh(modified: file.mtime)
    }
}

/// Two files show the same photo although their bytes differ (one was edited): the same camera date to the second
/// and no other exposure. False when either has no camera date. Reads both headers.
package func showSamePhoto(_ a: URL, _ b: URL) -> Bool {
    guard let one = FileNow(a)?.readCamera(), let other = FileNow(b)?.readCamera(),
          let taken = one.captured, taken == other.captured else { return false }
    return !one.exposureDiffers(from: other)
}

/// Capture time and exposure, as text so that they can be stored.
struct CameraFacts: Sendable, Equatable {
    /// Year to second, digits only. Not a date, so that the Mac's time zone
    /// cannot make one photo look like two.
    var captured: String?
    /// "time|f-number|ISO", empty where the photo has none; nil without any.
    var exposure: String?

    /// One value is on both sides and more than 10 % apart. The smallest camera
    /// step is 26 % (12 % for the f-number), rounding by a tool about 2 %.
    func exposureDiffers(from other: CameraFacts) -> Bool {
        guard let exposure, let theirs = other.exposure else { return false }
        return zip(Self.values(exposure), Self.values(theirs)).contains { a, b in
            guard let a, let b, a > 0, b > 0 else { return false }
            return abs(a - b) > 0.1 * max(a, b)
        }
    }

    private static func values(_ text: String) -> [Double?] {
        text.split(separator: "|", omittingEmptySubsequences: false).map { Double($0) }
    }

    /// The file was last written when the photo was taken. A camera card keeps
    /// the camera's own clock time and the Mac reads it in its own time zone, as
    /// here. Another zone only makes this false, which keeps the rating.
    func isFresh(modified: Double) -> Bool {
        guard let captured, captured.count == 14 else { return false }
        let digits = captured.compactMap(\.wholeNumberValue)
        guard digits.count == 14 else { return false }
        func number(_ range: Range<Int>) -> Int { digits[range].reduce(0) { $0 * 10 + $1 } }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        guard let taken = calendar.date(from: DateComponents(
            year: number(0..<4), month: number(4..<6), day: number(6..<8),
            hour: number(8..<10), minute: number(10..<12), second: number(12..<14))) else { return false }
        return abs(taken.timeIntervalSince1970 - modified) <= 600
    }
}

/// The regular file at a path now. One `stat`; the header only when asked for.
struct FileNow: Sendable {
    let url: URL
    let size: Int64
    let mtime: Double
    let created: Double
    /// The bytes are only in iCloud: opening the file would download it.
    let isRemote: Bool

    /// `flags` replaces the file's own flags (tests: only the system may set them).
    init?(_ url: URL, flags: UInt32? = nil) {
        #if DEBUG
        Self.onStat?()
        #endif
        var info = stat()
        let found = url.withUnsafeFileSystemRepresentation { path in
            path.map { stat($0, &info) == 0 } ?? false
        }
        guard found, info.st_mode & S_IFMT == S_IFREG else { return nil }
        self.url = url
        size = Int64(info.st_size)
        mtime = Double(info.st_mtimespec.tv_sec) + Double(info.st_mtimespec.tv_nsec) / 1e9
        created = Double(info.st_birthtimespec.tv_sec) + Double(info.st_birthtimespec.tv_nsec) / 1e9
        isRemote = (flags ?? info.st_flags) & UInt32(SF_DATALESS) != 0
    }

    #if DEBUG
    /// Test seam: called for every look at a file.
    nonisolated(unsafe) static var onStat: (@Sendable () -> Void)?
    #endif
    /// Test seam: called for every header that is opened.
    nonisolated(unsafe) static var onHeaderRead: (@Sendable (URL) -> Void)?

    /// Opens the file. Nil when that is not possible or would download it.
    /// Never call this inside a database block.
    func readCamera() -> CameraFacts? {
        guard !isRemote else { return nil }
        Self.onHeaderRead?(url)
        let options = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithURL(url as CFURL, options),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, options) as? [CFString: Any]
        else { return nil }
        let exif = properties[kCGImagePropertyExifDictionary] as? [CFString: Any] ?? [:]
        var facts = CameraFacts()
        if let taken = exif[kCGImagePropertyExifDateTimeOriginal] as? String {
            // Separators vary between programs; the digits do not.
            let digits = String(taken.filter(\.isNumber).prefix(14))
            if digits.count == 14, !digits.hasPrefix("0000") { facts.captured = digits }   // else no clock set
        }
        let values = [exif[kCGImagePropertyExifExposureTime] as? Double,
                      exif[kCGImagePropertyExifFNumber] as? Double,
                      (exif[kCGImagePropertyExifISOSpeedRatings] as? [NSNumber])?.first?.doubleValue]
        if values.contains(where: { $0 != nil }) {
            facts.exposure = values.map { $0.map { "\($0)" } ?? "" }.joined(separator: "|")
        }
        return facts
    }
}

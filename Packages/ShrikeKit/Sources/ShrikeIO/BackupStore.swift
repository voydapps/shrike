//
//  BackupStore.swift
//  ShrikeIO
//
//  Copy-before-overwrite safety net. Every
//  time Shrike is about to overwrite or rewrite a user's file (Save,
//  lossless rotate, batch, revert), the current bytes are copied here
//  first. If the copy fails — or does not verify — the caller must not
//  overwrite.
//
//  Layout:
//      <root>/<yyyy-MM-dd>/<uuid>/<original filename>
//      <root>/<yyyy-MM-dd>/<uuid>/.shrike-backup.json     (BackupRecord)
//
//  Default root: ~/Library/Application Support/app.shrike/Backups
//  (the folder that also holds metadata.sqlite). Tests must inject their
//  own root.
//
//  `FileManager.copyItem` clones on APFS, so a backup is near-instant and
//  takes no extra space until one side changes; every copy is compared
//  with the file, every byte, before `backup` returns.
//
//  History ("chain") is per file. The oldest record of a file is its
//  *original* — the bytes before Shrike first changed it. Retention
//  (`shrike.backups.retentionDays`) never deletes the original while the
//  file still exists; the 10 GB cap (`shrike.backups.maxBytes`) reaps the
//  oldest non-original records first and never touches a record younger
//  than 24 h. A photo opened through a symbolic link has one history, the
//  real photo's: every lookup by URL and every backup follows the link.
//  A chain that holds the only copy of a photo that Shrike
//  removed and could not put back (`heldFor`) is never reaped;
//  only the user's "Delete All Backups…" removes it.
//

import CryptoKit
import Foundation
import os
import ShrikeCore

/// Why a backup was taken.
public enum BackupReason: String, Codable, Sendable, CaseIterable {
    case save
    case rotate
    case batch
    /// Safety copy of the current file taken just before `restore`.
    case restore
    /// Pre-revert bytes, taken by `revertToOriginal`.
    case revert
    /// The version an Undo Save removed, so Redo can put it back.
    case undo
    /// A file Copy / Move "Replace" is about to trash.
    case replace
}

/// Why a chain is held (`BackupRecord.heldFor`), and what is needed to put the photo back.
public struct BackupHold: Codable, Sendable, Equatable {
    /// The real path the file had.
    public let path: String
    /// The same for the files of one photo that went in one Replace or one Undo. Two photos that had the same
    /// name one after the other have different ones.
    public let photo: UUID
    /// Its stars and flag then; nil when they are not known.
    public let rating: Int?
    public let flagged: Bool?
    /// Held because it was not at its new place after a move between two network disks.
    var moved: BackupSafety?

    init(path: String, photo: UUID, stars: FileRecord?) {
        self.path = path
        self.photo = photo
        rating = stars?.rating
        flagged = stars?.flagged
    }

    var stars: FileRecord? { rating.map { FileRecord(rating: $0, flagged: flagged ?? false) } }
}

/// Marks a safety copy: of a file that was deleted on one network disk because it had been moved to another. It is
/// needed only until it is sure that the photo is at its new place (`FileOps.settleSafetyCopies`). It is no history
/// of a photo: neither the retention time nor the size limit applies to it, and it takes no room from backups. The
/// place where the photo should be is `BackupRecord.detachedFrom`, which follows the photo.
public struct BackupSafety: Codable, Sendable, Equatable {
    /// The same for all files of one photo.
    let photo: UUID
    /// Where the file was, and where it was going: a crash can come before the store hears that it arrived.
    let source: String
    let goal: String
    /// The move is over. From now on it proves that the photo is there when Shrike finds it to take it elsewhere.
    var hasLanded = false
    /// The user was asked and does not want it.
    var isReleased = false
}

/// A class only to keep the app small: copying fifteen fields in line at every step is a lot of code. Every field
/// is a constant, so it still behaves as a value. The file on disk is the same.
public final class BackupRecord: Codable, Sendable, Hashable, Identifiable {
    public let id: UUID
    /// Canonical path of the file that was backed up (see `CanonicalPath`).
    public let originalPath: String
    /// Absolute path of the copy inside the backup root.
    public let backupPath: String
    public let createdAt: Date
    public let reason: BackupReason
    /// Byte size of the copy. `nil` for records written before verification landed.
    public let byteSize: Int64?
    /// Hex SHA-256 over (size ‖ first MiB ‖ last MiB). `nil` for old records.
    public let checksum: String?
    /// Position in the file's chain when taken (0 = original). Breaks
    /// ties between records with the same date. `nil` for old records.
    public let sequence: Int?
    /// What the file looked like right after Shrike wrote it (size and modification time).
    /// Backup chains are keyed by path, so a different photo that later gets the same path
    /// (a camera card after a format) must not inherit the chain: it matches only while the
    /// file still looks like this. `nil` for old records and for records of a file that
    /// Shrike did not write afterwards (Replace); those always match.
    public let writtenSize: Int64?
    public let writtenModified: Int64?   // nanoseconds since 1970
    /// Set when the chain was put aside because the file at its path is a different photo. A chain
    /// put aside is deleted only when retention has run out counted from this moment, never because
    /// "its path does not exist" (that would delete the only copy of an original at once).
    public let detachedAt: Date?
    /// The real path whose chain was put aside (see `detachedAt`). While a file sits there the
    /// original is kept; only when none does, the retention clock from `detachedAt` applies.
    public let detachedFrom: String?
    /// Content hash (`BackupStore.fingerprint`: size, first and last MiB) of the file Shrike wrote.
    /// Used only when the size matches and the date does not (a sync tool, a FAT volume, another
    /// app touched the file): same hash = same file. `nil` for records without one.
    public let writtenChecksum: String?
    /// Set while this chain holds the only copy of a photo that Shrike removed and has not put back
    /// (a Replace that failed half way, a crash): the real path the photo had, and more. Neither retention nor the
    /// size cap deletes anything of such a chain, not even its newest record, which is the photo itself.
    /// An ordinary move back to a real path clears it. Every record of the chain carries it. `nil` for all
    /// other records. (Shrike 0.2.36 and older ignore it: there the chain is on the retention clock.)
    public let heldFor: BackupHold?
    /// Set for a safety copy of a move between two network disks. (Shrike 0.2.36 and older ignore it: there the
    /// copy is on the retention clock.)
    public let safety: BackupSafety?

    public static func == (a: BackupRecord, b: BackupRecord) -> Bool {
        a === b || (a.id == b.id && a.originalPath == b.originalPath && a.backupPath == b.backupPath && a.createdAt == b.createdAt
            && a.reason == b.reason && a.byteSize == b.byteSize && a.checksum == b.checksum && a.sequence == b.sequence
            && a.writtenSize == b.writtenSize && a.writtenModified == b.writtenModified && a.detachedAt == b.detachedAt
            && a.detachedFrom == b.detachedFrom && a.writtenChecksum == b.writtenChecksum && a.heldFor == b.heldFor
            && a.safety == b.safety)
    }
    public func hash(into hasher: inout Hasher) { hasher.combine(id) }

    public var originalURL: URL { URL(fileURLWithPath: originalPath) }
    public var backupURL: URL { URL(fileURLWithPath: backupPath) }

    public init(id: UUID, originalPath: String, backupPath: String, createdAt: Date,
                reason: BackupReason, byteSize: Int64? = nil, checksum: String? = nil,
                sequence: Int? = nil, writtenSize: Int64? = nil, writtenModified: Int64? = nil,
                detachedAt: Date? = nil, writtenChecksum: String? = nil, detachedFrom: String? = nil,
                heldFor: BackupHold? = nil, safety: BackupSafety? = nil) {
        self.safety = safety
        self.heldFor = heldFor
        self.detachedFrom = detachedFrom
        self.writtenChecksum = writtenChecksum
        self.detachedAt = detachedAt
        self.writtenSize = writtenSize
        self.writtenModified = writtenModified
        self.id = id
        self.originalPath = originalPath
        self.backupPath = backupPath
        self.createdAt = createdAt
        self.reason = reason
        self.byteSize = byteSize
        self.checksum = checksum
        self.sequence = sequence
    }

    func with(originalPath: String? = nil, backupPath: String? = nil) -> BackupRecord {
        BackupRecord(id: id, originalPath: originalPath ?? self.originalPath,
                     backupPath: backupPath ?? self.backupPath, createdAt: createdAt,
                     reason: reason, byteSize: byteSize, checksum: checksum,
                     sequence: sequence, writtenSize: writtenSize, writtenModified: writtenModified,
                     detachedAt: detachedAt, writtenChecksum: writtenChecksum, detachedFrom: detachedFrom,
                     heldFor: heldFor, safety: safety)
    }

    /// The safety copy with another mark, for a photo that should be at `place` since `clock`.
    func with(safety: BackupSafety, place: String?, clock: Date?) -> BackupRecord {
        BackupRecord(id: id, originalPath: originalPath, backupPath: backupPath, createdAt: createdAt,
                     reason: reason, byteSize: byteSize, checksum: checksum, sequence: sequence,
                     detachedAt: clock ?? detachedAt, detachedFrom: place, safety: safety)
    }

    /// The same record with another real path to guard (a put-aside chain follows its photo).
    func withDetachedFrom(_ path: String) -> BackupRecord {
        BackupRecord(id: id, originalPath: originalPath, backupPath: backupPath, createdAt: createdAt,
                     reason: reason, byteSize: byteSize, checksum: checksum, sequence: sequence,
                     writtenSize: writtenSize, writtenModified: writtenModified,
                     detachedAt: detachedAt, writtenChecksum: writtenChecksum, detachedFrom: path,
                     heldFor: heldFor, safety: safety)
    }

    /// The same record with the hold set or cleared (see `heldFor`). `clock`: the moment the
    /// retention clock starts when the hold ends.
    /// A safety copy that is held is no longer waiting for its photo; when the user does not want it, it is one
    /// again, for a last day.
    func held(for hold: BackupHold?, clock: Date?) -> BackupRecord {
        if hold == nil, var moved = heldFor?.moved {
            moved.isReleased = true
            return with(safety: moved, place: nil, clock: clock)
        }
        var hold = hold
        if let safety { hold?.moved = safety }
        return heldRecord(for: hold, clock: clock)
    }

    private func heldRecord(for hold: BackupHold?, clock: Date?) -> BackupRecord {
        BackupRecord(id: id, originalPath: originalPath, backupPath: backupPath, createdAt: createdAt,
                     reason: reason, byteSize: byteSize, checksum: checksum, sequence: sequence,
                     writtenSize: writtenSize, writtenModified: writtenModified,
                     detachedAt: clock ?? detachedAt, writtenChecksum: writtenChecksum, detachedFrom: safety == nil ? detachedFrom : nil,
                     heldFor: hold)
    }

    /// The record after its chain moved to `path`. `detached` is set EXPLICITLY: an ordinary move
    /// (rename, Undo of a Replace) passes nil and so clears any put-aside mark and any hold.
    func moved(to path: String, detached: (at: Date, from: String?)?, holdFor held: BackupHold?) -> BackupRecord {
        BackupRecord(id: id, originalPath: path, backupPath: backupPath, createdAt: createdAt,
                     reason: reason, byteSize: byteSize, checksum: checksum, sequence: sequence,
                     writtenSize: writtenSize, writtenModified: writtenModified,
                     detachedAt: detached?.at, writtenChecksum: writtenChecksum, detachedFrom: detached?.from,
                     heldFor: detached == nil ? nil : held ?? heldFor, safety: detached == nil ? nil : safety)
    }

    func with(written stamp: (size: Int64, modified: Int64, checksum: String?)) -> BackupRecord {
        BackupRecord(id: id, originalPath: originalPath, backupPath: backupPath, createdAt: createdAt,
                     reason: reason, byteSize: byteSize, checksum: checksum, sequence: sequence,
                     writtenSize: stamp.size, writtenModified: stamp.modified, detachedAt: detachedAt,
                     writtenChecksum: stamp.checksum, detachedFrom: detachedFrom,
                     heldFor: heldFor, safety: safety)
    }

    /// Chain order: oldest first; same date → lower sequence first.
    static func chainOrder(_ a: BackupRecord, _ b: BackupRecord) -> Bool {
        if a.createdAt != b.createdAt { return a.createdAt < b.createdAt }
        return (a.sequence ?? 0) < (b.sequence ?? 0)
    }
}

/// Pencil-badge state of a file.
public enum BackupState: String, Sendable, Hashable {
    /// Shrike never changed this file.
    case none
    /// Shrike changed it; the original is kept.
    case edited
    /// The file was put back to its original (newest record is a revert).
    case reverted
}

public struct BackupAvailability: Sendable {
    public let canRevert: Bool
    public let originalDate: Date?
    public let latestDate: Date?
    public let originalRecord: BackupRecord?
}

/// A FILE whose only copy is in the backups, held until it is put back (`BackupStore.heldPhotos()`). The
/// files of one photo have the same `photo`: put them back in one call.
public struct HeldPhoto: Sendable, Equatable, Identifiable {
    public enum State: Sendable, Hashable {
        /// The photo's name is free: it can go back.
        case missing
        /// Another file has the name. The photo can go back under a " 2" name. (It can also be the new
        /// photo of a Replace that worked just before a crash.)
        case nameTaken
        /// The folder, or its disk, is not there now.
        case folderUnavailable
    }
    public let id: UUID
    /// The same for the RAW, the JPEG and the sidecar of one photo. Group by this first and never by name
    /// alone: two photos that had one name after the other can both be held.
    public let photo: UUID
    /// Where the photo was.
    public let url: URL
    public let heldSince: Date
    public let byteSize: Int64?
    public let state: State
    /// For `.folderUnavailable`: the name of the disk when it is the disk that is not connected.
    public let missingDisk: String?
    /// Nothing was replaced here: Shrike moved the photo to `folder` on another network disk, and it is not there. (Or
    /// it could not look for a month, because the disk is not connected; then `state` is `.folderUnavailable`.)
    public var wasMoved = false

    public var name: String { url.lastPathComponent }
    public var folder: URL { url.deletingLastPathComponent() }

    /// Of the names of one photo's files, those where a file means "there is a new photo": the photo files.
    /// Another app can write a new sidecar, and that is no new photo. A held sidecar on its own has only
    /// its own name.
    package static func photoNames(_ urls: [URL]) -> [URL] {
        let photos = urls.filter(ImageFormat.isSupported)
        return photos.isEmpty ? urls : photos
    }
}

/// What one `reap` pass did.
public struct ReapReport: Sendable, Equatable {
    /// Backup folders deleted.
    public var removed: Int
    /// Bytes those folders held.
    public var freedBytes: Int64
    /// Store size after the pass.
    public var totalBytes: Int64
    /// Still over `maxBytes` after the pass (only young or original
    /// records are left).
    public var overCap: Bool
}

/// How full the backup store is. Cheap: it reads the in-memory index.
public struct BackupUsage: Sendable, Equatable {
    /// Everything, also `safetyCopyBytes`: this is what "Delete All Backups" frees.
    public let usedBytes: Int64
    /// The size cap in bytes; 0 = no cap.
    public let capBytes: Int64
    /// Safety copies of moves between two network disks. They go by themselves after about a day and do not count
    /// against the cap, so `usedBytes` can be larger than the cap without `isOverCap`.
    public var safetyCopyBytes: Int64 = 0
    public var isOverCap: Bool { capBytes > 0 && usedBytes - safetyCopyBytes > capBytes }
}

public enum BackupError: Error, Sendable, Equatable {
    case sourceMissing
    case copyFailed(underlying: String)
    /// The backup volume is full (the backup-failed alert names the volume).
    case insufficientSpace(volumeName: String)
    case recordWriteFailed(underlying: String)
    case backupMissing
    case restoreFailed(underlying: String)
}

public actor BackupStore {

    /// `~/Library/Application Support` (a per-process temp folder under
    /// XCTest, so `.shared` can never back up into the user's Library).
    private static let applicationSupport: URL = ShrikeDataPaths.applicationSupportBase

    /// `~/Library/Application Support/app.shrike/Backups`.
    public static let defaultRoot: URL = applicationSupport
        .appendingPathComponent("app.shrike", isDirectory: true)
        .appendingPathComponent("Backups", isDirectory: true)

    /// Process-wide store at `defaultRoot`. App code uses this; tests
    /// build their own with a temp root.
    public static let shared = BackupStore()

    static let recordFileName = ".shrike-backup.json"
    /// Bytes hashed at each end of a file when verifying a copy.
    static let verifyWindow = 1 << 20
    /// Records younger than this survive the size cap.
    static let capGrace: TimeInterval = 86_400
    /// How long a safety copy waits before somebody looks whether its photo is at its place.
    package static let safetyTime: TimeInterval = 86_400
    /// How long it waits for a disk that is not connected before the user is asked.
    static let safetyPatience: TimeInterval = 30 * 86_400
    /// The folder of a safety copy, so that one without a record (a crash) is known for what it is.
    static let safetySuffix = "moving"

    /// Extended attributes that describe the *file*, not its bytes. They
    /// are carried over when a restore swaps in older bytes, so the
    /// rating, flag and Finder tags stay as the user last set them.
    static let carriedAttributes = [
        FileAttributes.ratingName,
        FileAttributes.flagName,
        "com.apple.metadata:_kMDItemUserTags",
    ]

    typealias Copier = @Sendable (_ from: URL, _ to: URL) throws -> Void

    public nonisolated let root: URL
    private let now: @Sendable () -> Date
    private let retentionDays: @Sendable () -> Int
    private let maxBytes: @Sendable () -> Int64
    private let copier: Copier
    /// `copier` is the system's own copy, so a long one can be made with progress instead (`FileContent.copy`).
    private let copiesWithProgress: Bool

    private var reapedThisSession = false
    /// Records by chain key (`CanonicalPath`), oldest first. Loaded lazily.
    private var index: [String: [BackupRecord]]?
    /// Real-path key -> keys of the put-aside chains that guard that path (`detachedFrom`). Built once
    /// with the index, so a Batch move of thousands of photos does not scan the store per file.
    private var detachedBy: [String: Set<String>]?
    /// Record id -> key of the chain that holds it. Built with the index and kept in step by insert,
    /// delete and every chain move, so a restore finds a record's chain without scanning the store
    /// (a Batch Undo of thousands of restores stays linear).
    private var recordKeys: [UUID: String]?
    /// Backup folders whose record can't be read, with the folder's day.
    private var orphans: [(entry: URL, day: Date?)] = []

    public init(
        root: URL = BackupStore.defaultRoot,
        retentionDays: @escaping @Sendable () -> Int = { Prefs.backupRetentionDays },
        maxBytes: @escaping @Sendable () -> Int64 = { Prefs.backupMaxBytes },
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.init(root: root, retentionDays: retentionDays, maxBytes: maxBytes,
                  now: now,
                  copier: { try FileManager.default.copyItem(at: $0, to: $1) }, copiesWithProgress: true)
    }

    /// Test seam: `copier` replaces the file copy (to simulate a bad copy).
    init(
        root: URL,
        retentionDays: @escaping @Sendable () -> Int,
        maxBytes: @escaping @Sendable () -> Int64,
        now: @escaping @Sendable () -> Date,
        copier: @escaping Copier,
        copiesWithProgress: Bool = false
    ) {
        self.copiesWithProgress = copiesWithProgress
        self.root = root
        self.retentionDays = retentionDays
        self.maxBytes = maxBytes
        self.now = now
        self.copier = copier
    }

    // MARK: - Backup

    /// Copy `url` into the store and verify the copy. Throws if the file
    /// is missing or the copy / record can't be written or verified — the
    /// caller must then NOT go on to overwrite the original.
    @discardableResult
    public func backup(_ link: URL, reason: BackupReason) throws -> BackupRecord {
        let url = SymbolicLink.realFile(of: link)     // a copy of a link would be no backup at all
        guard FileManager.default.fileExists(atPath: url.path) else { throw BackupError.sourceMissing }
        cleanUpOnce()
        guard let record = try adopt(try makeCopy(of: url), reason: reason) else {
            throw BackupError.copyFailed(underlying: "the file changed while it was copied")
        }
        return record
    }

    /// The same with a copy that was made before the caller had its turn. When the file has changed since, or
    /// there is no such copy, the backup is made now.
    @discardableResult
    package func backup(_ link: URL, using ready: PreparedBackup?, reason: BackupReason) throws -> BackupRecord {
        if let ready {
            if ready.source.path != SymbolicLink.realFile(of: link).path { discard(ready) }
            else if let record = try adopt(ready, reason: reason) { return record }
        }
        return try backup(link, reason: reason)
    }

    /// A complete, compared copy of a file that has no record yet, so it is no backup yet.
    /// A class, like `BackupRecord`: every field is a constant.
    package final class PreparedBackup: Sendable {
        let source: URL
        let stamp: FileStamp
        package let copy: URL
        let id: UUID
        let size: Int64
        let checksum: String
        init(source: URL, stamp: FileStamp, copy: URL, id: UUID, size: Int64, checksum: String) {
            self.source = source; self.stamp = stamp; self.copy = copy; self.id = id; self.size = size; self.checksum = checksum
        }
    }

    /// The long part of a backup, copying and comparing, away from the store and before `FileWorkGate`: a
    /// big photo holds up neither the grid nor other windows. `backup(_:using:reason:)` checks again that the file
    /// is still the same; a copy that is not used goes with `discard`.
    ///
    /// `goOn` hears how many of twice the file's bytes are done (copied, then compared); false ends it with a
    /// `CancellationError`.
    package nonisolated func prepareBackup(_ link: URL, isSafetyCopy: Bool = false, goOn: (@Sendable (Int64) -> Bool)? = nil) async throws -> PreparedBackup {
        let url = SymbolicLink.realFile(of: link)
        guard FileManager.default.fileExists(atPath: url.path) else { throw BackupError.sourceMissing }
        // Reads the store's folder first: a copy without a record is a leftover to it. A safety copy for a Move
        // starts no clean-up of older backups.
        if isSafetyCopy { await prepare() } else { await cleanUpOnce() }
        return try makeCopy(of: url, isSafetyCopy: isSafetyCopy, goOn: goOn)
    }

    package nonisolated func discard(_ ready: PreparedBackup) { Self.removeFolder(of: ready.copy) }

    private static func removeFolder(of copy: URL) {
        let folder = copy.deletingLastPathComponent()
        FileOps.unlock(own: copy)
        try? FileManager.default.removeItem(at: folder)
        removeIfEmpty(folder.deletingLastPathComponent())
    }

    /// The first backup of a session, and nothing else, reaps (retention + cap).
    private func cleanUpOnce() {
        prepare()
        guard !reapedThisSession else { return }
        reapedThisSession = true
        _ = reap()
    }

    /// Copies `url` into a folder of its own and compares every byte. Whoever asks for a backup overwrites
    /// or deletes the photo next and trusts this copy alone, so it is worth reading both files once more.
    /// (A Move to another disk does not do this, see `FileOps.checkComplete`.)
    private nonisolated func makeCopy(of url: URL, isSafetyCopy: Bool = false, goOn: ((Int64) -> Bool)? = nil) throws -> PreparedBackup {
        var stopped = false
        let half = FileOps.fileSize(url)
        func heard(_ done: Int64) -> Bool {
            if !stopped, let goOn, !goOn(done) { stopped = true }
            return !stopped
        }
        let fm = FileManager.default
        guard let stamp = FileStamp(of: url) else { throw BackupError.sourceMissing }
        let id = UUID()
        let dir = root
            .appendingPathComponent(Self.dayFolderName(for: now()), isDirectory: true)
            .appendingPathComponent(id.uuidString + (isSafetyCopy ? "." + Self.safetySuffix : ""), isDirectory: true)
        let copyURL = dir.appendingPathComponent(url.lastPathComponent)
        do {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            if goOn != nil, copiesWithProgress { try FileContent.copy(url, copyURL, goOn: heard) } else { try copier(url, copyURL) }
            FileOps.unlock(own: copyURL)     // or it could never be cleaned up
        } catch {
            Self.removeFolder(of: copyURL)
            if stopped { throw CancellationError() }
            if Self.isOutOfSpace(error) {
                throw BackupError.insufficientSpace(volumeName: Self.volumeName(of: root))
            }
            throw BackupError.copyFailed(underlying: "\(error)")
        }
        // The quick checksum goes into the record, and finds most damage at once.
        do {
            let src = try Self.fingerprint(url)
            let dst = try Self.fingerprint(copyURL)
            guard src == dst, FileContent.isSame(url, copyURL, goOn: goOn == nil ? nil : { heard(half + $0) }) else {
                if stopped { throw CancellationError() }
                throw BackupError.copyFailed(
                    underlying: "verification failed (\(src.size) → \(dst.size) bytes)")
            }
            return PreparedBackup(source: url, stamp: stamp, copy: copyURL, id: id, size: src.size, checksum: src.sum)
        } catch let e as BackupError {
            Self.removeFolder(of: copyURL)
            throw e
        } catch {
            Self.removeFolder(of: copyURL)
            if error is CancellationError { throw error }
            throw BackupError.copyFailed(underlying: "verification failed: \(error)")
        }
    }

    // MARK: - Safety copies

    /// Room for a safety copy of `size` bytes: 5 GB stay free on the disk. The limit for backups does not count
    /// here, because these copies go by themselves.
    package nonisolated func hasRoom(for size: Int64) -> Bool {
        var place = root
        while !FileManager.default.fileExists(atPath: place.path), place.path != "/" { place.deleteLastPathComponent() }
        let free = (try? place.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]))?.volumeAvailableCapacityForImportantUsage
        return free.map { $0 - size > 5_000_000_000 } ?? true
    }

    /// Files `ready` as a safety copy (`BackupSafety`): its file is deleted next, because `stays` is there. `place`: the
    /// one of the two where the photo's history is now, which it follows from there. Nil, and the copy is gone,
    /// when the file is not the one that was copied any more. The record that comes back names the real path, for
    /// putting the file back.
    package func keepAside(_ ready: PreparedBackup, photo: UUID, stays: URL, guarding place: URL) throws -> BackupRecord? {
        prepare()
        guard isStillGood(ready) else { return nil }
        let url = ready.source
        let aside = url.deletingLastPathComponent().appendingPathComponent(".shrike-stale-\(UUID().uuidString)-\(url.lastPathComponent)")
        let safety = BackupSafety(photo: photo, source: CanonicalPath.of(url), goal: CanonicalPath.of(stays))
        let record = BackupRecord(id: ready.id, originalPath: CanonicalPath.of(aside), backupPath: ready.copy.path, createdAt: now(),
                                  reason: .replace, byteSize: ready.size, checksum: ready.checksum, sequence: 0, detachedAt: now(),
                                  detachedFrom: CanonicalPath.of(place), safety: safety)
        do { try Self.writeRecord(record, in: ready.copy.deletingLastPathComponent()) } catch {
            discard(ready)
            throw Self.isOutOfSpace(error) ? BackupError.insufficientSpace(volumeName: Self.volumeName(of: root))
                                           : BackupError.recordWriteFailed(underlying: "\(error)")
        }
        insert(record)
        detachedBy?[Self.key(for: place), default: []].insert(Self.key(for: aside))
        return record.with(originalPath: CanonicalPath.of(url))
    }

    /// The operation that made these safety copies is over, and the histories are where their photos are.
    package func landed(_ copies: [BackupRecord]) {
        prepare()
        for copy in copies {
            guard let filed = filed(copy.id), var safety = filed.safety, !safety.hasLanded else { continue }
            safety.hasLanded = true
            replace(filed, with: filed.with(safety: safety, place: filed.detachedFrom, clock: nil))
        }
    }

    private func filed(_ id: UUID) -> BackupRecord? {
        recordKeys?[id].flatMap { index?[$0]?.first { $0.id == id } }
    }

    /// For a safety copy, which is alone in its chain. Keeps `detachedBy` in step.
    private func replace(_ old: BackupRecord, with new: BackupRecord) {
        guard let key = recordKeys?[old.id] else { return }
        if let place = old.detachedFrom { detachedBy?[Self.key(for: URL(fileURLWithPath: place))]?.remove(key) }
        if let place = new.detachedFrom { detachedBy?[Self.key(for: URL(fileURLWithPath: place)), default: []].insert(key) }
        index?[key] = [new]
        do { try Self.writeRecord(new, in: new.backupURL.deletingLastPathComponent()) } catch {
            Self.log.error("safety copy not saved: \(error.localizedDescription, privacy: .public)")
        }
    }

    private func landedSafetyCopies(at key: String) -> [BackupRecord] {
        (detachedBy?[key] ?? []).compactMap { index?[$0]?.first }.filter { $0.safety?.hasLanded == true }
    }

    /// The safety copies of photos that are at `urls` right now, for a delete by Shrike: `forget` them after it.
    package func safetyCopies(ofPhotosAt urls: [URL]) -> [BackupRecord] {
        prepare()
        return urls.flatMap { url in landedSafetyCopies(at: Self.key(for: url)).filter { isPhoto(of: $0, at: url) } }
    }

    /// Every one of these copies is still in the store.
    package func has(_ copies: [BackupRecord]) -> Bool {
        prepare()
        return copies.allSatisfy { recordKeys?[$0.id] != nil }
    }

    /// The file at `url` is the photo of this safety copy. The same size is enough; when the photo was changed since,
    /// its history or its camera date says so.
    private func isPhoto(of copy: BackupRecord, at url: URL) -> Bool {
        guard let size = Self.writeStamp(of: url)?.size else { return false }
        return size == copy.byteSize || history(of: copy, at: url) != nil || Self.wasEdited(copy.backupURL, to: url)
    }

    /// Shrike changed the photo at `url` after the move: the backup it made for that is the photo as it was moved. (A
    /// backup from before the move came along and proves nothing.) By the quick checksum, which does not see the middle
    /// of a big file.
    private func history(of copy: BackupRecord, at url: URL) -> BackupRecord? {
        guard copy.checksum != nil else { return nil }
        return chain(for: url).first { $0.createdAt > copy.createdAt && $0.checksum == copy.checksum && $0.byteSize == copy.byteSize }
    }

    /// The file at `url` has other bytes but is the same photo. A sidecar changes whenever its RAW is developed.
    /// `ofOneSize`: a picture of the very same size with other bytes is broken rather than edited.
    static func wasEdited(_ copy: URL, to url: URL, ofOneSize: Bool = false) -> Bool {
        ["xmp", "aae"].contains(url.pathExtension.lowercased()) || (!ofOneSize && showSamePhoto(copy, url))
    }

    /// A safety copy whose time is over.
    /// A class, like `BackupRecord`: every field is a constant.
    package final class DueCopy: Sendable {
        package let record: BackupRecord
        package let photo: UUID
        /// Where the photo should be, and where else it can be after a crash.
        package let place: URL
        package let others: [URL]
        /// The backup of the photo as it was moved, by its quick checksum.
        package let history: BackupRecord?
        /// Held already; it only goes when the photo turns up after all.
        package let isHeld: Bool
        /// It has waited for its disk long enough.
        package let isOverdue: Bool
        init(record: BackupRecord, photo: UUID, place: URL, others: [URL], history: BackupRecord?, isHeld: Bool, isOverdue: Bool) {
            self.record = record; self.photo = photo; self.place = place; self.others = others
            self.history = history; self.isHeld = isHeld; self.isOverdue = isOverdue
        }
    }

    /// Safety copies that are a day old, and the held ones. Those the user does not want go here, and so does what a
    /// crash left of a copy that was never finished: its file was not deleted.
    package func dueSafetyCopies() -> [DueCopy] {
        prepare()
        let now = self.now()
        orphans.removeAll { orphan in
            guard Self.isHalfSafetyCopy(orphan.entry), let day = orphan.day, day < now.addingTimeInterval(-2 * Self.safetyTime),
                  (try? FileManager.default.removeItem(at: orphan.entry)) != nil else { return false }
            Self.removeIfEmpty(orphan.entry.deletingLastPathComponent())
            return true
        }
        return Array((index ?? [:]).values).compactMap { chain -> DueCopy? in
            guard let record = chain.first, let clock = record.detachedAt else { return nil }
            let hold = Self.hold(of: chain)
            guard let safety = hold?.moved ?? record.safety, hold != nil || now >= clock.addingTimeInterval(Self.safetyTime) else { return nil }
            if hold == nil, safety.isReleased { _ = delete(record); return nil }
            let place = URL(fileURLWithPath: hold?.path ?? record.detachedFrom ?? safety.goal)
            return DueCopy(record: record, photo: safety.photo, place: place, others: [safety.goal, safety.source].map { URL(fileURLWithPath: $0) },
                           history: history(of: record, at: place), isHeld: hold != nil,
                           isOverdue: now >= clock.addingTimeInterval(Self.safetyPatience))
        }
    }

    /// The end of a safety copy, from what was seen at `due.place`. Nothing when the photo was moved meanwhile.
    /// `holdAt`: the photo is not there; it is held, to be put back at that path.
    package func settle(_ due: DueCopy, holdAt path: URL? = nil, stars: FileRecord? = nil) {
        prepare()
        guard let filed = filed(due.record.id), filed.detachedFrom == due.record.detachedFrom, filed.heldFor == due.record.heldFor,
              let key = recordKeys?[filed.id] else { return }
        if let path { setHold(BackupHold(path: CanonicalPath.of(path), photo: due.photo, stars: stars), key: key, clock: nil) }
        else { _ = delete(filed) }
    }

    /// Nobody needs this copy: the file it is of was not deleted, or is back.
    package func forget(_ record: BackupRecord) {
        prepare()
        if let key = recordKeys?[record.id], let filed = index?[key]?.first(where: { $0.id == record.id }) { _ = delete(filed) }
    }

    /// The copy is there and its file has not changed since. A network disk can give a file another date by
    /// itself: then the content decides. Otherwise the copy goes.
    private func isStillGood(_ ready: PreparedBackup) -> Bool {
        if FileManager.default.fileExists(atPath: ready.copy.path),
           FileStamp(of: ready.source) == ready.stamp || FileContent.isSame(ready.source, ready.copy) { return true }
        discard(ready)
        return false
    }

    /// Makes `ready` a backup: the short part, which needs the caller's turn, because it moves histories. Nil,
    /// and the copy is gone, when the file is not the one that was copied any more.
    package func adopt(_ ready: PreparedBackup, reason: BackupReason) throws -> BackupRecord? {
        prepare()
        let url = ready.source, dir = ready.copy.deletingLastPathComponent()
        guard isStillGood(ready) else { return nil }

        // A chain that no longer matches the file belongs to another photo: put it aside (it stays
        // in the store until the normal clean-up) so this file starts its own chain.
        if !chainMatches(chain(for: url), file: url) {
            // `backup()` has no channel for a count: the failure is logged.
            if detach(chainAt: url).failed > 0 { Self.log.error("backup: a stale chain could not be fully saved") }
        }
        let record = BackupRecord(
            id: ready.id,
            originalPath: CanonicalPath.of(url),
            backupPath: ready.copy.path,
            createdAt: now(),
            reason: reason,
            byteSize: ready.size,
            checksum: ready.checksum,
            sequence: chain(for: url).last.map { ($0.sequence ?? 0) + 1 } ?? 0
        )
        do {
            try Self.writeRecord(record, in: dir)
        } catch {
            discard(ready)
            throw BackupError.recordWriteFailed(underlying: "\(error)")
        }
        insert(record)
        return record
    }

    // MARK: - Written fingerprint

    /// Size and modification time of `url` now (lstat). Nil when it can't be read.
    static func writeStamp(of url: URL) -> (size: Int64, modified: Int64)? {
        var st = stat()
        guard stat(url.path, &st) == 0 else { return nil }
        return (Int64(st.st_size), Int64(st.st_mtimespec.tv_sec) * 1_000_000_000 + Int64(st.st_mtimespec.tv_nsec))
    }

    /// Call right after Shrike has written `url` (save, rotate, restore). The newest record of
    /// its chain remembers how the file looks now. From then on the chain applies only while the
    /// file still looks like that. Returns false when the record could not be updated on disk
    /// (the in-memory chain is updated anyway).
    @discardableResult
    public func noteWritten(_ link: URL) -> Bool {
        let url = SymbolicLink.realFile(of: link)
        prepare()
        let key = Self.key(for: url)
        checkedMismatch[key] = nil     // the file was just written: forget any "already hashed, different" note
        guard let recs = index?[key], !recs.isEmpty, let basic = Self.writeStamp(of: url) else { return true }
        // Hash what Shrike just wrote (3 MiB at most), so a later date change can be told from a different file.
        let stamp = (size: basic.size, modified: basic.modified, checksum: try? Self.contentHashV2(url))
        // The fingerprint belongs to the CHAIN: every record carries it, so deleting any record
        // (retention, cap) can never lose it.
        var ok = true
        // Newest record FIRST: it is the one the match is decided by, so a pass that stops half way
        // (a failed write, a crash) still leaves it right.
        for (i, rec) in recs.enumerated().reversed() {
            let updated = rec.with(written: stamp)
            index?[key]?[i] = updated
            do { try Self.writeRecord(updated, in: updated.backupURL.deletingLastPathComponent()) } catch { ok = false }
        }
        return ok
    }

    /// True while the file at `url` is the one Shrike last wrote (or nothing says otherwise).
    private func chainMatches(_ chain: [BackupRecord], file url: URL) -> Bool {
        // The NEWEST record decides. A newest record without a stamp (a save that began and did not
        // reach `noteWritten`: a crash, a power loss) means "unknown", so it matches.
        guard let stamped = chain.last,
              let size = stamped.writtenSize, let modified = stamped.writtenModified,
              let now = Self.writeStamp(of: url) else { return true }
        // Other size: a different file.
        guard now.size == size else { return false }
        // Exactly the date Shrike saw: the same file, stat only (the grid path stays cheap).
        if now.modified == modified { return true }
        // A chain without a hash (written before hashes) has only the date tolerance (HFS+ 1 s, FAT 2 s).
        guard let sum = stamped.writtenChecksum else { return abs(now.modified - modified) <= Self.dateTolerance }
        // Same size, other date, a hash is stored: confirm by content, whatever the drift.
        let key = Self.key(for: url)
        if let seen = checkedMismatch[key], seen.size == now.size, seen.modified == now.modified { return false }
        guard let current = try? Self.contentHash(url, like: sum) else { return false }
        if current == sum {
            // Same content: remember the new date so this is paid once.
            for (i, rec) in (index?[key] ?? []).enumerated() {
                let updated = rec.with(written: (size: size, modified: now.modified, checksum: rec.writtenChecksum ?? sum))
                index?[key]?[i] = updated
                do { try Self.writeRecord(updated, in: updated.backupURL.deletingLastPathComponent()) } catch {
                    Self.log.error("re-stamp not saved: \(error.localizedDescription, privacy: .public)")
                }
            }
            return true
        }
        checkedMismatch[key] = now     // do not hash again until the file changes
        return false
    }

    /// Date drift that still counts as the same file: 2 s.
    static let dateTolerance: Int64 = 2_000_000_000
    private var checkedMismatch: [String: (size: Int64, modified: Int64)] = [:]

    /// The chain for `url`, or empty when the file on disk is no longer the one Shrike wrote
    /// (another photo took the path, or another app changed it).
    private func activeChain(for url: URL) -> [BackupRecord] {
        let all = chain(for: url)
        return chainMatches(all, file: url) ? all : []
    }

    // MARK: - Restore / revert

    /// Put the backed-up bytes back at the original path (atomic replace).
    /// The current file, if any, is backed up first (reason `.restore`) so
    /// a restore can itself be undone; that safety record is returned.
    /// Rating, flag and Finder tags on the file are kept.
    @discardableResult
    public nonisolated func restore(_ record: BackupRecord) async throws -> BackupRecord? {
        await FileWorkGate.shared.enter(.restore, at: record.originalURL)
        defer { FileWorkGate.shared.leave() }
        return try await restoreLogging(record)
    }

    private func restoreLogging(_ record: BackupRecord) throws -> BackupRecord? {
        let (safety, notSaved) = try restoreUnderGate(record)
        // No channel for a count here (UI callers, `LosslessRotator.undo`): the failure is logged.
        if notSaved > 0 { Self.log.error("restore: the restored photo's history could not be fully saved") }
        return safety
    }

    /// `restore`, plus how many photos' backup information could not be saved (0 or 1): a record of the
    /// chain the heal moved back, or its new stamp, could not be written (in memory the chain is right;
    /// after a relaunch it may be filed at the old place). For callers with a `backupsNotSaved` channel.
    package nonisolated func restoreReporting(_ record: BackupRecord) async throws -> (safety: BackupRecord?, notSaved: Int) {
        await FileWorkGate.shared.enter(.restore, at: record.originalURL)
        defer { FileWorkGate.shared.leave() }
        return try await restoreUnderGate(record)
    }

    /// `restoreReporting` for a caller that holds `FileWorkGate`.
    package func restoreUnderGate(_ record: BackupRecord) throws -> (safety: BackupRecord?, notSaved: Int) {
        prepare()
        // Bytes first. The safety copy of whatever file sits at the path joins THAT file's own chain (or
        // starts a new chain as its record 0), so it is never filed in another photo's chain.
        let safety = try restoreBytes(from: record.backupURL, to: record.originalURL, safetyReason: .restore, everyByte: isHeld(record))
        // Then the chain of the restored record becomes the live chain at the path again, if it was put
        // aside; `rekey` puts the chain that holds the safety copy aside under the path guard.
        guard let failed = healParkedChain(of: record) else { return (safety, 0) }
        let stamped = noteWritten(record.originalURL)
        return (safety, failed > 0 || !stamped ? 1 : 0)
    }

    /// The record's chain was put aside (a Replace victim on the clock, `detachForReplace`; or a chain
    /// guarded by this very path, e.g. the safety copy of an export that an Undo replaced, which a Redo
    /// brings back). Its bytes are at the path again, so its chain goes back to the path: Revert gives the
    /// restored photo's OWN original. Called only after the bytes are back, so a failed restore moves no
    /// chain. Not for chains that followed a rename or Trash move (not put aside) and not for chains that
    /// guard another path. Returns nil when no chain moved, else how many records could not be saved.
    private func healParkedChain(of record: BackupRecord) -> Int? {
        let target = Self.key(for: record.originalURL)
        guard let liveKey = recordKeys?[record.id], liveKey != target,
              let first = index?[liveKey]?.first, first.detachedAt != nil else { return nil }
        if let from = first.detachedFrom, Self.key(for: URL(fileURLWithPath: from)) != target { return nil }
        return rekey(from: URL(fileURLWithPath: first.originalPath), to: record.originalURL)
    }

    /// Batch Undo of a Replace victim whose Trash copy is gone and whose name another file now has: the
    /// victim comes back from `record` at the FREE path `url` (a " 2" name next to the old one; never over
    /// a file), and the record's own chain moves there with the guards that follow it. Bytes first: when
    /// this throws (a file is at `url`, the folder is not writable) no chain has moved. Returns how many
    /// photos' backup information could not be saved (0 or 1).
    package func restoreUnderGate(_ record: BackupRecord, toFreePath url: URL) throws -> Int {
        prepare()
        guard !FileManager.default.fileExists(atPath: url.path) else {
            throw BackupError.restoreFailed(underlying: "a file is at \(url.lastPathComponent)")
        }
        _ = try restoreBytes(from: record.backupURL, to: url, safetyReason: .restore, everyByte: isHeld(record))   // no file there: no safety copy
        var failed = 0
        if let key = recordKeys?[record.id], let first = index?[key]?.first {
            failed += rekey(from: URL(fileURLWithPath: first.originalPath), to: url)
        }
        if !noteWritten(url) { failed += 1 }
        return failed > 0 ? 1 : 0
    }

    /// Store the current bytes (reason `.revert`), then put the
    /// file's original — its oldest record — back atomically. Returns the
    /// pre-revert record (Undo restores it).
    @discardableResult
    public nonisolated func revertToOriginal(_ url: URL) async throws -> BackupRecord {
        await FileWorkGate.shared.enter(.revert, at: url)
        defer { FileWorkGate.shared.leave() }
        return try await revertUnderGate(url)
    }

    private func revertUnderGate(_ link: URL) throws -> BackupRecord {
        let url = SymbolicLink.realFile(of: link)
        prepare()
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw BackupError.sourceMissing
        }
        guard let original = activeChain(for: url).first else { throw BackupError.backupMissing }
        guard let safety = try restoreBytes(from: original.backupURL, to: url,
                                            safetyReason: .revert) else {
            throw BackupError.sourceMissing
        }
        return safety
    }

    /// The record's chain holds the only copy of a photo.
    private func isHeld(_ record: BackupRecord) -> Bool {
        recordKeys?[record.id].flatMap { index?[$0] }.map(Self.isHeld) ?? false
    }

    /// `everyByte`: the hold ends with this restore, so the file that is written is compared completely
    /// with the backup before it gets its name.
    private func restoreBytes(from backup: URL, to original: URL,
                              safetyReason: BackupReason, everyByte: Bool = false) throws -> BackupRecord? {
        let activeWork = ActiveWork.shared.begin(kind: .restore, detail: original.lastPathComponent)
        defer { ActiveWork.shared.end(activeWork) }
        let fm = FileManager.default
        guard fm.fileExists(atPath: backup.path) else { throw BackupError.backupMissing }
        NetworkDate.settle(original)
        let before = FileStamp(of: original)
        if before != nil { try FileOps.checkCanChange(original) }
        var safety: BackupRecord?
        var carried: [String: Data?] = [:]
        if fm.fileExists(atPath: original.path) {
            safety = try self.backup(original, reason: safetyReason)
            for name in Self.carriedAttributes {
                carried[name] = ExtendedAttribute.read(name, at: original)
            }
        }
        TemporaryFileSweeper.sweep(in: original.deletingLastPathComponent())   // old crash leftovers
        let tmp = original.deletingLastPathComponent().appendingPathComponent(
            TemporaryFileSweeper.hiddenTempName(for: original.lastPathComponent, marker: "shrikerestore"))
        do {
            try copier(backup, tmp)
            FileOps.unlock(own: tmp)         // backups of older versions can have it
            guard !everyByte || FileContent.isSame(tmp, backup) else {
                throw BackupError.restoreFailed(underlying: "the copy of \(original.lastPathComponent) is not complete")
            }
            // Another app's version saved since the safety copy is in no backup: it stays.
            guard FileStamp(of: original) == before else {
                throw BackupError.restoreFailed(underlying: "\(original.lastPathComponent) was changed at the same moment")
            }
            if before != nil {
                try FileOps.replace(original, with: tmp)
            } else {
                try FileOps.renameExclusive(from: tmp, to: original)
            }
        } catch {
            FileOps.removeOwn(tmp)
            if let safety, let lost = bringBackIfGone(safety) { throw lost }
            throw BackupError.restoreFailed(underlying: "\(error)")
        }
        for (name, value) in carried {
            if let value {
                ExtendedAttribute.write(value, name: name, at: original)
            } else {
                ExtendedAttribute.remove(name, at: original)
            }
        }
        if safety != nil { noteWritten(original) }   // the newest record is the safety copy
        return safety
    }

    /// After a failed save over `record`'s photo, of which `record` is the backup made for it: the photo is at its
    /// place, or it comes back. When that is not possible either, its backups are held, so they never
    /// expire and Kept Photos has it, and the error says so.
    package func bringBackIfGone(_ record: BackupRecord, stars: FileRecord? = nil) -> FileOpsError? {
        let url = record.originalURL
        guard !FileOps.exists(url) || FileOps.isLeftover(url) else { return nil }
        _ = try? restoreUnderGate(record)
        if FileContent.isSame(url, record.backupURL) { return nil }
        detachForReplace(chainAt: url, untilRestored: true, stars: stars)
        // A disk that was pulled took nothing away. The hold ends by itself when the photo is there again (`heldPhotos`).
        let folder = url.deletingLastPathComponent()
        if !FileOps.isDirectory(folder) {
            return .io(url, reason: "\(FileOps.unavailable(folder).errorDescription ?? "") A copy of the photo as it was is in Shrike's backups.")
        }
        return .io(url, reason: "The disk took the photo out of its folder. It is safe in Shrike's backups: put it back with Kept Photos.")
    }

    // MARK: - Lookup

    /// Every record for `url`, newest first.
    public func records(for url: URL) -> [BackupRecord] {
        prepare()
        return chain(for: SymbolicLink.realFile(of: url)).reversed()
    }

    /// Newest record for `url`, if any.
    public func latest(for url: URL) -> BackupRecord? {
        prepare()
        return chain(for: SymbolicLink.realFile(of: url)).last
    }

    /// Live path and backup availability, rather than an unconditional
    /// promise derived from an old badge/index entry.
    public func availability(for link: URL) -> BackupAvailability {
        let url = SymbolicLink.realFile(of: link)
        prepare()
        let records = activeChain(for: url)
        let original = records.first
        let exists = original.map { FileManager.default.isReadableFile(atPath: $0.backupPath) } ?? false
        return BackupAvailability(canRevert: exists && FileManager.default.fileExists(atPath: url.path),
                                  originalDate: exists ? original?.createdAt : nil,
                                  latestDate: records.last?.createdAt, originalRecord: exists ? original : nil)
    }

    /// Every readable record in the store, unordered.
    public func allRecords() -> [BackupRecord] {
        prepare()
        return (index ?? [:]).values.flatMap { $0 }
    }

    /// Pencil-badge state for one file.
    public func state(for link: URL) -> BackupState {
        let url = SymbolicLink.realFile(of: link)
        prepare()
        return state(ofChain: activeChain(for: url), file: url)
    }

    /// Batched `state(for:)` for the grid: one call per visible page.
    public func states(for urls: [URL]) -> [URL: BackupState] {
        prepare()
        var out: [URL: BackupState] = [:]
        out.reserveCapacity(urls.count)
        guard index?.isEmpty == false else { return Dictionary(uniqueKeysWithValues: Set(urls).map { ($0, .none) }) }
        for url in urls {
            let file = SymbolicLink.realFile(of: url)
            out[url] = state(ofChain: activeChain(for: file), file: file)
        }
        return out
    }

    private func state(ofChain chain: [BackupRecord], file: URL) -> BackupState {
        guard let newest = chain.last, let original = chain.first else { return .none }
        switch newest.reason {
        case .revert:
            return .reverted
        case .restore, .undo:
            // A restore / undo may have put the original bytes back.
            if let sum = original.checksum,
               let current = try? Self.fingerprint(file),
               current.size == original.byteSize, current.sum == sum {
                return .reverted
            }
            return .edited
        case .save, .rotate, .batch:
            return .edited
        case .replace:
            // The newest record is the copy taken before a Replace. A Replace moves the victim's chain
            // away, so a live chain ends with it only when the victim is back at its path (Undo, or a
            // Replace that failed). Edited only when Shrike put it back (the heal stamps the chain) and
            // there is history before it; an unstamped chain (0.2.32 left victims' chains under the new
            // photo on a volume with no Trash) stays as before.
            return chain.count > 1 && newest.writtenSize != nil ? .edited : .none
        }
    }

    /// The file at `old` now lives at `new` (rename / move done by
    /// Shrike): its chain follows it so the original stays protected.
    ///
    /// Returns how many records could not be written to disk (0 = all good). The chain follows
    /// the file in memory either way, but a record that failed still names the old path on
    /// disk, so after the next launch that chain would be lost. The failure is
    /// logged; a caller that can tell the user may do so.
    @discardableResult
    public func rekey(from old: URL, to new: URL) -> Int {
        prepare()
        let oldKey = Self.key(for: old)
        guard oldKey != Self.key(for: new) else { return 0 }
        // First, the put-aside chains that guard the OLD real path now guard the new one, whether or
        // not the photo has a chain of its own at `old`. Only here, never in the private
        // core: `detach(chainAt:)` moves a chain away because the FILE at that path changed, and the
        // other put-aside chains still guard that path.
        let safety = landedSafetyCopies(at: oldKey)
        let failed = rewriteReferrers(from: oldKey, to: new) + rekey(from: old, to: new, detached: nil)
        // Shrike had the photo in its hands: it was there.
        for copy in safety where isPhoto(of: copy, at: new) { forget(copy) }
        return failed
    }

    /// Rewrites `detachedFrom` of every chain that names `oldKey` and saves it. Returns how many
    /// records could not be saved. Cost: one small JSON write per record of each referring chain.
    private func rewriteReferrers(from oldKey: String, to new: URL) -> Int {
        guard let stales = detachedBy?[oldKey], !stales.isEmpty else { return 0 }
        let (failed, followed) = pointGuards(stales, at: new)
        detachedBy?[oldKey] = nil
        if !followed.isEmpty { detachedBy?[Self.key(for: new), default: []].formUnion(followed) }
        return failed
    }

    /// Points the given put-aside chains at `path`; returns the failures and the chains that still exist.
    private func pointGuards(_ keys: Set<String>, at path: URL) -> (failed: Int, followed: Set<String>) {
        let newPath = CanonicalPath.of(path)
        var failed = 0
        var followed = Set<String>()
        for staleKey in keys {
            guard let recs = index?[staleKey], !recs.isEmpty else { continue }   // reaped meanwhile
            for (i, rec) in recs.enumerated() {
                let updated = rec.withDetachedFrom(newPath)
                index?[staleKey]?[i] = updated
                do { try Self.writeRecord(updated, in: updated.backupURL.deletingLastPathComponent()) } catch {
                    failed += 1
                    Self.log.error("detachedFrom not saved: \(error.localizedDescription, privacy: .public)")
                }
            }
            followed.insert(staleKey)
        }
        return (failed, followed)
    }

    /// Puts the chain at `url` aside under a throw-away name with the retention clock and NO path guard:
    /// it is deleted when retention runs out, never kept because some file sits at a path. For chains
    /// that belong to a photo that is gone (a Replace victim, a history without proof of its photo).
    @discardableResult
    package func parkWithClock(chainAt url: URL) -> (aside: URL, failed: Int) {
        park(chainAt: url, holdFor: nil)
    }

    private func park(chainAt url: URL, holdFor hold: BackupHold?) -> (aside: URL, failed: Int) {
        prepare()
        let name = ".shrike-stale-\(UUID().uuidString)-\(url.lastPathComponent)"
        let aside = url.deletingLastPathComponent().appendingPathComponent(name)
        checkedMismatch[Self.key(for: url)] = nil
        let failed = rekey(from: url, to: aside, detached: (now(), nil), holdFor: hold)
        return (aside, failed)
    }

    /// Does the file at `file` look like the photo whose chain is filed at `chainURL`? nil = no proof
    /// either way (no chain, or its newest record has no stamp). No side effects: it never re-stamps
    /// and never touches the caches of the file's own chain.
    package func chainStampMatches(chainAt chainURL: URL, file: URL) -> Bool? {
        prepare()
        guard let newest = chain(for: chainURL).last, let size = newest.writtenSize,
              let modified = newest.writtenModified, let now = Self.writeStamp(of: file) else { return nil }
        guard now.size == size else { return false }
        // The next photo of a burst can have the same size and date. Under another name the content decides.
        if now.modified == modified, newest.writtenChecksum == nil || Self.key(for: chainURL) == Self.key(for: file) { return true }
        guard let sum = newest.writtenChecksum, let current = try? Self.contentHash(file, like: sum) else { return false }
        return current == sum
    }

    /// For a Replace: the photo at `url` is another photo than the one that takes its place. Its active
    /// chain is put aside as usual, and its OLDER put-aside chains (guards of `url`) are parked under
    /// that chain, so they follow the victim and not whatever photo sits at `url` next.
    /// Not for `backup()`'s stale branch: there the older guards are the same photo's.
    /// Cost: one small JSON write per record of each older guard.
    ///
    /// `untilRestored`: the victim is about to be deleted and the new photo is not at its place yet. The
    /// chain is then held (`heldFor`) until `startClock(chainAt:)` or until the victim is back,
    /// so a failure or a crash in between never puts the only copy on the clock. `photo` is the same for all
    /// files of one photo; `stars` are its rating and flag now.
    @discardableResult
    package func detachForReplace(chainAt url: URL, untilRestored: Bool = false, photo: UUID = UUID(),
                                  stars: FileRecord? = nil) -> (aside: URL, failed: Int) {
        prepare()
        let urlKey = Self.key(for: url)
        // The replaced photo has a backup of its own now. Another photo's safety copy goes on waiting at `url`.
        let safety = landedSafetyCopies(at: urlKey)
        for copy in safety where isPhoto(of: copy, at: url) { forget(copy) }
        let older = (detachedBy?[urlKey] ?? []).filter { index?[$0]?.first?.safety == nil }
        // The victim is kept by the retention clock only, not by the file that now sits at
        // its path: otherwise every Replace would keep a full-size copy for as long as any file is there.
        let result = park(chainAt: url, holdFor: untilRestored ? BackupHold(path: CanonicalPath.of(url), photo: photo, stars: stars) : nil)
        let (failed, followed) = pointGuards(older, at: result.aside)
        detachedBy?[urlKey]?.subtract(older)
        if !followed.isEmpty { detachedBy?[Self.key(for: result.aside), default: []].formUnion(followed) }
        return (result.aside, result.failed + failed)
    }

    /// The new photo is at its place: the replaced photo's chain, held since `detachForReplace`, goes on
    /// the retention clock, counted from now. A record that can't be written stays held on disk (it is
    /// kept too long, never too short), so there is nothing to report to the user.
    package func startClock(chainAt aside: URL) {
        setHold(nil, key: Self.key(for: aside), clock: now())
    }

    /// The photo of `record` could not be put back: its chain is kept, wherever it is filed, until the
    /// photo is restored. Returns how many photos' backup information could not be saved (0 or 1).
    package func keepUntilRestored(_ record: BackupRecord, photo: UUID = UUID(), stars: FileRecord? = nil) -> Int {
        prepare()
        // Filed under its own path: that is the live chain of the photo there, with nothing to put back.
        guard let key = recordKeys?[record.id], key != Self.key(for: record.originalURL) else { return 0 }
        return setHold(BackupHold(path: record.originalPath, photo: photo, stars: stars), key: key, clock: nil) > 0 ? 1 : 0
    }

    @discardableResult
    private func setHold(_ hold: BackupHold?, key: String, clock: Date?) -> Int {
        prepare()
        var failed = 0
        for (i, rec) in (index?[key] ?? []).enumerated() where (rec.heldFor == nil) != (hold == nil) {
            let updated = rec.held(for: hold, clock: clock)
            if rec.safety != nil, let place = rec.detachedFrom { detachedBy?[Self.key(for: URL(fileURLWithPath: place))]?.remove(key) }
            index?[key]?[i] = updated
            do { try Self.writeRecord(updated, in: updated.backupURL.deletingLastPathComponent()) } catch {
                failed += 1
                Self.log.error("hold not saved: \(error.localizedDescription, privacy: .public)")
            }
        }
        return failed
    }

    // MARK: Held photos

    /// Every photo whose only copy is held here, oldest first. Waits for a running file operation, whose
    /// own old photos are held for a moment.
    public nonisolated func heldPhotos() async -> [HeldPhoto] {
        await FileWorkGate.shared.enter(.backups)
        defer { FileWorkGate.shared.leave() }
        await settleHeldUnderGate()                 // its disk was away, and is back with the photo on it
        return await heldPhotosUnderGate()
    }

    private func heldPhotosUnderGate() -> [HeldPhoto] {
        prepare()
        return (index ?? [:]).values.compactMap { chain -> HeldPhoto? in
            guard let newest = chain.last, let hold = Self.hold(of: chain),
                  FileManager.default.fileExists(atPath: newest.backupPath) else { return nil }
            let url = URL(fileURLWithPath: hold.path), folder = url.deletingLastPathComponent()
            let state: HeldPhoto.State = !FileOps.isDirectory(folder) ? .folderUnavailable : FileOps.exists(url) ? .nameTaken : .missing
            return HeldPhoto(id: newest.id, photo: hold.photo, url: url, heldSince: newest.detachedAt ?? newest.createdAt,
                             byteSize: newest.byteSize, state: state, missingDisk: FileOps.missingDisk(of: folder), wasMoved: hold.moved != nil)
        }.coldSorted { ($0.heldSince, $0.url.path) < ($1.heldSince, $1.url.path) }
    }

    /// Puts one photo back: all its files (`HeldPhoto.photo` is the same for them) under ONE name, with their
    /// history, stars and flag. That is the photo's own name, or, when a file of any of these names is there, a
    /// free " 2" name for all of them, so a RAW never ends up next to somebody else's JPEG. Never
    /// writes over a file. All or nothing: when it throws (a `FileOpsError`, with texts for the user)
    /// nothing was put back and every file is still held. Returns where each file is, by id.
    @discardableResult
    public nonisolated func restoreHeld(_ ids: [UUID], ratings: MetadataStore?) async throws -> [UUID: URL] {
        let work = ActiveWork.shared.begin(kind: .restore, detail: "Put back \(ids.count) file(s)")
        defer { ActiveWork.shared.end(work) }
        await FileWorkGate.shared.enter(.restore)
        defer { FileWorkGate.shared.leave() }
        let back = try await restoreHeldUnderGate(ids)
        for file in back { if let ratings, let stars = file.stars { await ratings.giveBack(stars, at: file.url) } }
        return Dictionary(uniqueKeysWithValues: back.map { ($0.id, $0.url) })
    }

    /// One file on its own. For a photo with several files use the ids of all of them in one call.
    @discardableResult
    public nonisolated func restoreHeld(_ id: UUID, ratings: MetadataStore? = nil) async throws -> URL {
        guard let url = try await restoreHeld([id], ratings: ratings)[id] else { throw FileOpsError.notFound(root) }
        return url
    }

    package func restoreHeldUnderGate(_ ids: [UUID]) throws -> [(id: UUID, url: URL, stars: FileRecord?)] {
        prepare()
        var files: [(id: UUID, key: String, record: BackupRecord, hold: BackupHold)] = []
        for id in ids where !files.contains(where: { $0.id == id }) {
            guard let key = recordKeys?[id], let chain = index?[key], let record = chain.last, let hold = Self.hold(of: chain),
                  FileManager.default.fileExists(atPath: record.backupPath) else {
                throw FileOpsError.io(root, reason: "This photo is not in Shrike's backups any more.")
            }
            files.append((id, key, record, hold))
        }
        guard let first = files.first else { return [] }
        let urls = files.map { URL(fileURLWithPath: $0.hold.path) }
        let folder = URL(fileURLWithPath: first.hold.path).deletingLastPathComponent()
        let notOne = FileOpsError.io(folder, reason: "These files do not belong to one photo.")
        // One name for all is right only for files that had one name before, by the rule Replace took them away.
        guard urls.allSatisfy({ $0.deletingLastPathComponent().path == folder.path }), Self.areDistinct(urls.map(\.lastPathComponent)),
              Set(urls.map { FileOps.groupKey($0.lastPathComponent) }).count == 1 else { throw notOne }
        guard FileOps.isDirectory(folder) else { throw FileOps.unavailable(folder) }
        if let shown = urls.first(where: { FileOps.isLeftover($0) }) { throw FileOps.stillShown(shown, FileOps.tryAgain) }

        let group = ImageGrouping.group(urls, options: .init(keepOrphanCompanions: true)).first
        let stem = group.map(FileOps.stem(of:)) ?? urls[0].deletingPathExtension().lastPathComponent
        let targets = FileOps.freeNames(for: urls.map(\.lastPathComponent), stem: stem, in: folder).map { folder.appendingPathComponent($0) }
        guard Self.areDistinct(targets.map(\.lastPathComponent)) else { throw notOne }

        // Every file completely under a hidden name, then the names, then the histories. Until the last file
        // is at its place no chain has moved, so a failure leaves all of them held.
        var temps: [URL] = []
        var placed: [(url: URL, file: FileOps.PlacedFile?)] = []
        var target = targets[0]
        do {
            for (file, to) in zip(files, targets) {
                target = to
                let temp = folder.appendingPathComponent(TemporaryFileSweeper.hiddenTempName(for: to.lastPathComponent, marker: "shrikerestore"))
                temps.append(temp)
                try copier(file.record.backupURL, temp)
                guard FileContent.isSame(temp, file.record.backupURL) else {        // every byte: the hold ends here
                    throw FileOpsError.io(to, reason: "The copy is not complete.")
                }
                try FileOps.flush(temp)
            }
            for (temp, to) in zip(temps, targets) {
                target = to
                try FileOps.renameExclusive(from: temp, to: to)
                placed.append((to, FileOps.PlacedFile(at: to)))
            }
        } catch {
            for temp in temps { try? FileManager.default.removeItem(at: temp) }
            for file in placed where file.file != nil && FileOps.PlacedFile(at: file.url) == file.file {
                try? FileManager.default.removeItem(at: file.url)
            }
            Self.log.error("put back: \(error.localizedDescription, privacy: .public)")
            throw FileOps.map(error, from: target, to: target)
        }
        for (file, to) in zip(files, targets) {
            guard let oldest = index?[file.key]?.first else { continue }
            if let moved = file.hold.moved {             // no history of the photo; it waits once more
                let path = CanonicalPath.of(to)
                replace(oldest, with: oldest.with(safety: BackupSafety(photo: moved.photo, source: moved.source, goal: path, hasLanded: true),
                                                  place: path, clock: now()))
                continue
            }
            rekey(from: URL(fileURLWithPath: oldest.originalPath), to: to)       // ends the hold
            noteWritten(to)
        }
        return zip(files, targets).map { ($0.id, $1, $0.hold.stars) }
    }

    /// No two of the names are one name on a disk that ignores case.
    private static func areDistinct(_ names: [String]) -> Bool {
        Set(names.map(CanonicalPath.fold)).count == names.count
    }

    /// The user does not want these files back: from now on their copies are kept for the retention time only.
    public func releaseHeld(_ ids: [UUID]) {
        prepare()
        for id in ids { if let key = recordKeys?[id] { setHold(nil, key: key, clock: now()) } }
    }

    public func releaseHeld(_ id: UUID) { releaseHeld([id]) }

    /// The user keeps the new photo and not this old one: `releaseHeld` for the files of ONE photo, but only
    /// while a photo really has one of its names. The question can be hours old, and without the new photo
    /// the held copy is the only one. False: nothing is there, nothing was released.
    public nonisolated func releaseHeldIfReplaced(_ ids: [UUID]) async -> Bool {
        await FileWorkGate.shared.enter(.backups)
        defer { FileWorkGate.shared.leave() }
        return await releaseHeldIfReplacedUnderGate(ids)
    }

    private func releaseHeldIfReplacedUnderGate(_ ids: [UUID]) -> Bool {
        prepare()
        let holds = ids.compactMap { recordKeys?[$0] }.compactMap { index?[$0]?.last?.heldFor }
        guard !holds.isEmpty else { return true }                // answered already
        guard HeldPhoto.photoNames(holds.map { URL(fileURLWithPath: $0.path) }).contains(where: FileOps.isProven) else { return false }
        releaseHeld(ids)
        return true
    }

    /// At launch: a held photo that is at its place after all (a crash just before the delete, the user
    /// copied it back) gets its history back and is not held any more. Only when every byte is the same and the
    /// file there has no history of its own. The comparison runs outside the store: a big file must not
    /// hold up the grid.
    package nonisolated func settleHeldUnderGate() async {
        for (id, copy, url) in await heldAtTheirPlace() where FileContent.isSame(copy, url) { await endHold(id, at: url) }
    }

    private func heldAtTheirPlace() -> [(id: UUID, copy: URL, url: URL)] {
        prepare()
        return (index ?? [:]).values.compactMap { chain in
            guard let newest = chain.last, let hold = Self.hold(of: chain), hold.moved == nil else { return nil }
            let url = URL(fileURLWithPath: hold.path)
            guard self.chain(for: url).isEmpty, isContent(of: newest, at: url) else { return nil }
            return (newest.id, newest.backupURL, url)
        }
    }

    private func endHold(_ id: UUID, at url: URL) {
        guard let key = recordKeys?[id], let oldest = index?[key]?.first, chain(for: url).isEmpty else { return }
        rekey(from: URL(fileURLWithPath: oldest.originalPath), to: url)
    }

    /// The file at `url` has the size and the quick checksum (first and last MiB) of `record`. A first look:
    /// never enough to delete something or to end a hold (`FileContent.isSame`).
    package func isContent(of record: BackupRecord, at url: URL) -> Bool {
        guard let sum = record.checksum, let current = try? Self.fingerprint(url) else { return false }
        return current.size == record.byteSize && current.sum == sum
    }

    /// Puts the chain at `url` aside under a throw-away name and starts the retention clock.
    /// The chain keeps its original while a file still sits at `url` (see `keepsOriginal`); the clock
    /// only matters once no file is there. A plain `rekey` back to the real path clears the mark.
    @discardableResult
    package func detach(chainAt url: URL) -> (aside: URL, failed: Int) {
        detach(chainAt: url, guarding: url)
    }

    /// Puts the chain at `url` aside, guarded by the path `anchor` (where the photo is believed to
    /// live now) instead of by `url`. Used by recovery when it cannot prove which photo a history
    /// belongs to but the photo is alive at `anchor`.
    @discardableResult
    package func detach(chainAt url: URL, guarding anchor: URL) -> (aside: URL, failed: Int) {
        let name = ".shrike-stale-\(UUID().uuidString)-\(url.lastPathComponent)"
        let aside = url.deletingLastPathComponent().appendingPathComponent(name)
        checkedMismatch[Self.key(for: url)] = nil
        var failed = rekey(from: url, to: aside, detached: (now(), CanonicalPath.of(anchor)))
        let urlKey = Self.key(for: url), anchorKey = Self.key(for: anchor)
        // Other put-aside chains that guarded `url` follow the anchor too: the photo lives there now, and
        // left behind they would fall to the clock.
        if urlKey != anchorKey {
            let others = (detachedBy?[urlKey] ?? []).subtracting([Self.key(for: aside)])
            if !others.isEmpty {
                let moved = pointGuards(others, at: anchor)
                failed += moved.failed
                detachedBy?[urlKey]?.subtract(others)
                detachedBy?[anchorKey, default: []].formUnion(moved.followed)
            }
        }
        detachedBy?[anchorKey, default: []].insert(Self.key(for: aside))
        return (aside, failed)
    }

    @discardableResult
    private func rekey(from old: URL, to new: URL, detached: (at: Date, from: String?)?, holdFor hold: BackupHold? = nil) -> Int {
        prepare()
        let oldKey = Self.key(for: old)
        let newKey = Self.key(for: new)
        guard oldKey != newKey, let moving = index?[oldKey], !moving.isEmpty else { return 0 }
        // The target path already has a chain: it belongs to another photo. Put it aside, never merge
        // two photos' histories.
        var failed = 0
        if let existing = index?[newKey], !existing.isEmpty { failed += detach(chainAt: new).failed }
        let newPath = CanonicalPath.of(new)
        var moved: [BackupRecord] = []
        for rec in moving {
            let updated = rec.moved(to: newPath, detached: detached, holdFor: hold)
            do { try Self.writeRecord(updated, in: rec.backupURL.deletingLastPathComponent()) } catch {
                failed += 1
                Self.log.error("rekey: record \(rec.id.uuidString, privacy: .public) not saved: \(error.localizedDescription, privacy: .public)")
            }
            moved.append(updated)
        }
        index?[oldKey] = nil
        index?[newKey, default: []].append(contentsOf: moved)
        for rec in moved { recordKeys?[rec.id] = newKey }
        if let chain = index?[newKey] { index?[newKey] = chain.coldSorted(by: BackupRecord.chainOrder) }
        return failed
    }

    private static let log = Logger(subsystem: "app.shrike", category: "backups")

    // MARK: - Size

    /// Bytes held by the store (logical size of every copy; APFS clones
    /// may take less on disk). Editing tab readout and the cap check.
    public func totalBytes() -> Int64 {
        prepare()
        var total: Int64 = 0
        for recs in (index ?? [:]).values {
            for rec in recs { total += Self.size(of: rec) }
        }
        for orphan in orphans { total += Self.directorySize(orphan.entry) }
        return total
    }

    private func safetyCopyBytes() -> Int64 {
        let copies = (index ?? [:]).values.filter { Self.isSafety($0) }.joined().reduce(Int64(0)) { $0 + Self.size(of: $1) }
        return orphans.reduce(copies) { Self.isHalfSafetyCopy($1.entry) ? $0 + Self.directorySize($1.entry) : $0 }
    }

    /// A safety copy, waiting or held.
    private static func isSafety(_ chain: [BackupRecord]) -> Bool { chain.first?.safety != nil || hold(of: chain)?.moved != nil }
    private static func isHalfSafetyCopy(_ entry: URL) -> Bool { entry.pathExtension == safetySuffix }

    /// Bytes used, the cap, and whether the store is over it (for one line in Settings).
    public func usage() -> BackupUsage {
        BackupUsage(usedBytes: totalBytes(), capBytes: maxBytes(), safetyCopyBytes: safetyCopyBytes())
    }

    // MARK: - Reap

    /// Retention then size cap. Only the first backup of a session starts it
    /// (`cleanUpOnce`). Deletion is permanent.
    @discardableResult
    public func reap(now date: Date? = nil) -> ReapReport {
        prepare()
        let now = date ?? self.now()
        var report = ReapReport(removed: 0, freedBytes: 0, totalBytes: 0, overCap: false)

        // 1. Retention.
        let (count, freed) = purgeExpired(days: retentionDays(), now: now)
        report.removed += count
        report.freedBytes += freed

        // 2. Size cap.
        // Held copies are never removed. Counted here, they would make other photos' records go instead.
        // Safety copies neither: they have their own clean-up.
        let held = (index ?? [:]).values.filter { Self.isHeld($0) && !Self.isSafety($0) }.joined().reduce(Int64(0)) { $0 + Self.size(of: $1) }
        let safety = safetyCopyBytes()
        var total = totalBytes() - held - safety
        let cap = maxBytes()
        if cap > 0, total > cap {
            let graceCutoff = now.addingTimeInterval(-Self.capGrace)
            var nonOriginals: [BackupRecord] = []
            var orphanedOriginals: [BackupRecord] = []
            for recs in (index ?? [:]).values {
                guard let first = recs.first, !Self.isHeld(recs), first.safety == nil else { continue }
                let fileExists = keepsOriginal(first, now: now)
                for (i, rec) in recs.enumerated() where rec.createdAt < graceCutoff {
                    if i == 0 {
                        // Never the original of a file that still exists.
                        if !fileExists { orphanedOriginals.append(rec) }
                    } else {
                        nonOriginals.append(rec)
                    }
                }
            }
            let queue = nonOriginals.coldSorted(by: BackupRecord.chainOrder)
                + orphanedOriginals.coldSorted(by: BackupRecord.chainOrder)
            for rec in queue where total > cap {
                let size = Self.size(of: rec)
                if delete(rec) {
                    total -= size
                    report.removed += 1
                    report.freedBytes += size
                }
            }
        }
        report.totalBytes = total + held + safety
        report.overCap = cap > 0 && total + held > cap
        return report
    }

    /// Deletes EVERY backup copy in the store (the user's "Delete All Backups…").
    /// Only files inside the backup root go; the photos the backups were made from are
    /// never touched. After this, Revert to Original and Undo of a save have nothing to
    /// restore from. Returns how many backups and bytes went.
    /// Waits for a running file operation: the copy of an old photo can be the only one at that moment.
    @discardableResult
    public nonisolated func deleteAll() async -> (removed: Int, freedBytes: Int64) {
        await FileWorkGate.shared.enter(.backups)
        defer { FileWorkGate.shared.leave() }
        return await deleteAllUnderGate()
    }

    private func deleteAllUnderGate() -> (removed: Int, freedBytes: Int64) {
        prepare()
        var removed = 0
        var freed: Int64 = 0
        for recs in Array((index ?? [:]).values) {
            for rec in recs {
                let size = Self.size(of: rec)
                if delete(rec) { removed += 1; freed += size }
            }
        }
        let fm = FileManager.default
        var stillThere: [(entry: URL, day: Date?)] = []
        for orphan in orphans {
            let size = Self.directorySize(orphan.entry)
            if (try? fm.removeItem(at: orphan.entry)) != nil {
                removed += 1; freed += size
                Self.removeIfEmpty(orphan.entry.deletingLastPathComponent())
            } else {
                stillThere.append(orphan)
            }
        }
        orphans = stillThere
        return (removed, freed)
    }

    /// Retention pass only: delete records older than `days` days, except
    /// the original (oldest record) of a file that still exists. Returns
    /// how many were removed. `days < 0` keeps everything.
    @discardableResult
    public func purge(olderThan days: Int = Prefs.backupRetentionDays) -> Int {
        prepare()
        return purgeExpired(days: days, now: now()).removed
    }

    private func purgeExpired(days: Int, now: Date) -> (removed: Int, freed: Int64) {
        guard days >= 0 else { return (0, 0) }
        let cutoff = now.addingTimeInterval(-Double(days) * 86_400)
        var removed = 0
        var freed: Int64 = 0
        for recs in (index ?? [:]).values {
            guard let first = recs.first, !Self.isHeld(recs), first.safety == nil else { continue }
            let fileExists = keepsOriginal(first, now: now)
            for (i, rec) in recs.enumerated() where rec.createdAt < cutoff {
                if i == 0 && fileExists { continue }
                let size = Self.size(of: rec)
                if delete(rec) { removed += 1; freed += size }
            }
        }
        orphans.removeAll { orphan in
            guard let day = orphan.day, day < cutoff, !Self.isHalfSafetyCopy(orphan.entry) else { return false }
            let size = Self.directorySize(orphan.entry)
            guard (try? FileManager.default.removeItem(at: orphan.entry)) != nil else { return false }
            Self.removeIfEmpty(orphan.entry.deletingLastPathComponent())
            removed += 1
            freed += size
            return true
        }
        return (removed, freed)
    }

    /// The hold of a chain. Normally every record has it; when it was only partly written, the ones that do.
    private static func hold(of chain: [BackupRecord]) -> BackupHold? { chain.last { $0.heldFor != nil }?.heldFor }

    /// A chain with the only copy of a removed photo: no clean-up touches any of its records. One held
    /// record is enough, so a hold that was only partly written still protects the whole chain.
    private static func isHeld(_ chain: [BackupRecord]) -> Bool {
        chain.contains { $0.heldFor != nil }
    }

    /// True when the original of the chain whose first record is `first` must be kept. A chain that
    /// was put aside is kept until retention has run out counted from the moment it was put aside;
    /// any other chain while its file may still exist.
    private func keepsOriginal(_ first: BackupRecord, now: Date, depth: Int = 0) -> Bool {
        if first.heldFor != nil { return true }
        guard let detachedAt = first.detachedAt else { return Self.originalMayStillExist(atPath: first.originalPath) }
        // The chain was put aside, but a file still sits at the real path (another app changed it, a
        // Replace put another photo there): keep the original as 0.2.32 did. The store may stay over
        // its cap; `usage().isOverCap` says so.
        if let from = first.detachedFrom {
            if Self.originalMayStillExist(atPath: from) { return true }
            // Parked under a victim's put-aside chain (see `detachForReplace`): kept as long as that chain is.
            if depth < 8, let parent = index?[Self.key(for: URL(fileURLWithPath: from))]?.first,
               parent.detachedAt != nil, keepsOriginal(parent, now: now, depth: depth + 1) { return true }
        }
        // No file there any more: the retention clock counts from the moment the chain was put aside.
        let days = retentionDays()
        return days < 0 || now < detachedAt.addingTimeInterval(Double(days) * 86_400)
    }

    /// Whether the file a chain belongs to may still exist, so its original
    /// must be kept. False only when the file is truly gone: its folder (or
    /// volume) is present and the file is not there. A photo on an unplugged
    /// disk or network share (`/Volumes/<name>` not mounted), and an iCloud
    /// Drive file that macOS evicted (only `.<name>.icloud` is left), count
    /// as existing, so a reap while the disk is away never deletes the
    /// original that Revert to Original needs later.
    static func originalMayStillExist(atPath path: String) -> Bool {
        let fm = FileManager.default
        if fm.fileExists(atPath: path) { return true }
        let url = URL(fileURLWithPath: path)
        let folder = url.deletingLastPathComponent()
        let placeholder = folder.appendingPathComponent(".\(url.lastPathComponent).icloud")
        if fm.fileExists(atPath: placeholder.path) { return true }
        let parts = folder.pathComponents   // ["/", "Volumes", "Disk", ...]
        if parts.count >= 3, parts[1] == "Volumes" {
            let mount = "/Volumes/" + parts[2]
            if !fm.fileExists(atPath: mount) { return true }   // not mounted
        }
        return false
    }

    // MARK: - Index

    private func prepare() {
        if index == nil { loadIndex() }
    }

    private func chain(for url: URL) -> [BackupRecord] {
        index?[Self.key(for: url)] ?? []
    }

    private func insert(_ rec: BackupRecord) {
        let key = Self.key(for: rec.originalURL)
        index?[key, default: []].append(rec)
        if let chain = index?[key] { index?[key] = chain.coldSorted(by: BackupRecord.chainOrder) }
        recordKeys?[rec.id] = key
    }

    /// The key of the chain that holds the record `id`, or nil when it is not in the store.
    package func chainKey(ofRecord id: UUID) -> String? {
        prepare()
        return recordKeys?[id]
    }

    /// Remove a record's folder and drop it from the index.
    private func delete(_ rec: BackupRecord) -> Bool {
        let entry = rec.backupURL.deletingLastPathComponent()
        FileOps.unlock(own: rec.backupURL)
        guard (try? FileManager.default.removeItem(at: entry)) != nil else { return false }
        let key = Self.key(for: rec.originalURL)
        index?[key]?.removeAll { $0.id == rec.id }
        if index?[key]?.isEmpty == true { index?[key] = nil }
        Self.removeIfEmpty(entry.deletingLastPathComponent())
        recordKeys?[rec.id] = nil
        return true
    }

    private func loadIndex() {
        let fm = FileManager.default
        var idx: [String: [BackupRecord]] = [:]
        var lost: [(entry: URL, day: Date?)] = []
        for day in (try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? [] {
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: day.path, isDirectory: &isDir), isDir.boolValue else { continue }
            for entry in (try? fm.contentsOfDirectory(at: day, includingPropertiesForKeys: nil)) ?? [] {
                let json = entry.appendingPathComponent(Self.recordFileName)
                guard let data = try? Data(contentsOf: json),
                      var rec = try? Self.decoder.decode(BackupRecord.self, from: data) else {
                    lost.append((entry, Self.date(fromDayFolder: day.lastPathComponent)))
                    continue
                }
                // The root may have moved (legacy migration, user moved the
                // folder): trust where the record sits, not the stored path.
                let actual = entry.appendingPathComponent(rec.backupURL.lastPathComponent).path
                if actual != rec.backupPath {
                    rec = rec.with(backupPath: actual)
                    try? Self.writeRecord(rec, in: entry)
                }
                idx[Self.key(for: rec.originalURL), default: []].append(rec)
            }
        }
        for (key, chain) in idx where chain.count > 1 { idx[key] = chain.coldSorted(by: BackupRecord.chainOrder) }
        index = idx
        var referrers: [String: Set<String>] = [:]
        for (staleKey, recs) in idx {
            if let from = recs.first?.detachedFrom {
                referrers[Self.key(for: URL(fileURLWithPath: from)), default: []].insert(staleKey)
            }
        }
        detachedBy = referrers
        var keys: [UUID: String] = [:]
        for (key, recs) in idx { for rec in recs { keys[rec.id] = key } }
        recordKeys = keys
        orphans = lost
    }

    // MARK: - Helpers

    /// Chain key. Same string for every spelling of one file path
    /// (case-folded on case-insensitive volumes, like MetadataStore).
    static func key(for url: URL) -> String {
        CanonicalPath.key(url)
    }

    /// Version 2 content hash, stored as "2:<hex>": size ‖ first MiB ‖ a middle MiB (only when the
    /// file is longer than two windows) ‖ last MiB. An old hash without the prefix is version 1.
    static func contentHashV2(_ url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let size = Int64(try handle.seekToEnd())
        var hasher = SHA256()
        withUnsafeBytes(of: size.littleEndian) { hasher.update(bufferPointer: $0) }
        let window = Int64(verifyWindow)
        func read(at offset: Int64) throws -> Data {
            try handle.seek(toOffset: UInt64(offset))
            return try handle.read(upToCount: verifyWindow) ?? Data()
        }
        let head = try read(at: 0)
        hasher.update(data: head)
        if size > Int64(head.count) {
            if size > 2 * window { hasher.update(data: try read(at: size / 2 - window / 2)) }
            hasher.update(data: try read(at: max(Int64(head.count), size - window)))
        }
        return "2:" + hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// The hash of `url` computed the way `stored` was (an old hash is compared the old way).
    static func contentHash(_ url: URL, like stored: String) throws -> String {
        stored.hasPrefix("2:") ? try contentHashV2(url) : try fingerprint(url).sum
    }

    /// Size and SHA-256 over (size ‖ first MiB ‖ last MiB). Cheap on big
    /// files; catches truncation, empty clones and swapped files.
    static func fingerprint(_ url: URL) throws -> (size: Int64, sum: String) {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let size = Int64(try handle.seekToEnd())
        try handle.seek(toOffset: 0)
        var hasher = SHA256()
        withUnsafeBytes(of: size.littleEndian) { hasher.update(bufferPointer: $0) }
        let head = try handle.read(upToCount: verifyWindow) ?? Data()
        hasher.update(data: head)
        if size > Int64(head.count) {
            let tailStart = max(Int64(head.count), size - Int64(verifyWindow))
            try handle.seek(toOffset: UInt64(tailStart))
            hasher.update(data: try handle.read(upToCount: verifyWindow) ?? Data())
        }
        let sum = hasher.finalize().map { String(format: "%02x", $0) }.joined()
        return (size, sum)
    }

    private static func size(of rec: BackupRecord) -> Int64 {
        if let s = rec.byteSize { return s }
        let v = try? rec.backupURL.resourceValues(forKeys: [.fileSizeKey])
        return Int64(v?.fileSize ?? 0)
    }

    private static func directorySize(_ dir: URL) -> Int64 {
        let files = (try? FileManager.default.contentsOfDirectory(
            at: dir, includingPropertiesForKeys: [.fileSizeKey])) ?? []
        return files.reduce(0) {
            $0 + Int64((try? $1.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
        }
    }

    static func removeIfEmpty(_ dir: URL) {
        let fm = FileManager.default
        guard let items = try? fm.contentsOfDirectory(atPath: dir.path), items.allSatisfy({ $0 == ".DS_Store" }) else { return }
        for item in items { unlink(dir.appendingPathComponent(item).path) }
        rmdir(dir.path)          // unlike removeItem it does nothing when a copy was started in it just now
    }

    private static func writeRecord(_ rec: BackupRecord, in dir: URL) throws {
        let data = try encoder.encode(rec)
        try data.write(to: dir.appendingPathComponent(recordFileName), options: .atomic)
    }

    /// True for "disk full" by error code (Cocoa out-of-space, POSIX ENOSPC / EDQUOT), looking
    /// through underlying errors. Never by the words in the message.
    public static func isOutOfSpace(_ error: any Error) -> Bool {
        let ns = error as NSError
        if ns.domain == NSCocoaErrorDomain && ns.code == NSFileWriteOutOfSpaceError { return true }
        if ns.domain == NSPOSIXErrorDomain && (ns.code == Int(ENOSPC) || ns.code == Int(EDQUOT)) { return true }
        if let under = ns.userInfo[NSUnderlyingErrorKey] as? NSError {
            return isOutOfSpace(under)
        }
        return false
    }

    static func volumeName(of url: URL) -> String {
        var probe = url
        while !FileManager.default.fileExists(atPath: probe.path), probe.path != "/" {
            probe.deleteLastPathComponent()
        }
        return (try? probe.resourceValues(forKeys: [.volumeLocalizedNameKey]))?
            .volumeLocalizedName ?? "the startup disk"
    }

    private static var encoder: JSONEncoder {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .iso8601
        e.outputFormatting = [.prettyPrinted, .sortedKeys]
        return e
    }

    private static var decoder: JSONDecoder {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }

    static func dayFolderName(for date: Date) -> String {
        let c = Calendar(identifier: .gregorian).dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", c.year ?? 0, c.month ?? 0, c.day ?? 0)
    }

    static func date(fromDayFolder name: String) -> Date? {
        let parts = name.split(separator: "-").compactMap { Int($0) }
        guard parts.count == 3 else { return nil }
        return Calendar(identifier: .gregorian).date(
            from: DateComponents(year: parts[0], month: parts[1], day: parts[2]))
    }
}

// MARK: - Symbolic links

/// A symbolic link in a photo folder. Shrike edits, backs up and restores the photo it leads to; moving,
/// renaming, trashing or replacing the link touches only the link.
package enum SymbolicLink {
    package static func isLink(_ url: URL) -> Bool {
        var st = stat()
        return lstat(url.path, &st) == 0 && st.st_mode & S_IFMT == S_IFLNK
    }

    /// The file a link leads to (through links to links). Any other URL comes back as it is, for one lstat.
    package static func realFile(of url: URL) -> URL {
        isLink(url) ? url.resolvingSymlinksInPath() : url
    }
}

// MARK: - Raw extended attributes

/// Byte-level xattr access, used to carry file-level attributes across a
/// byte restore.
enum ExtendedAttribute {
    static func read(_ name: String, at url: URL) -> Data? {
        url.withUnsafeFileSystemRepresentation { path -> Data? in
            guard let path else { return nil }
            let size = getxattr(path, name, nil, 0, 0, 0)
            guard size >= 0 else { return nil }
            var buf = [UInt8](repeating: 0, count: size)
            let got = getxattr(path, name, &buf, size, 0, 0)
            guard got == size else { return nil }
            return Data(buf)
        }
    }

    @discardableResult
    static func write(_ value: Data, name: String, at url: URL) -> Bool {
        url.withUnsafeFileSystemRepresentation { path -> Bool in
            guard let path else { return false }
            return value.withUnsafeBytes { raw in
                setxattr(path, name, raw.baseAddress, raw.count, 0, 0) == 0
            }
        }
    }

    static func remove(_ name: String, at url: URL) {
        url.withUnsafeFileSystemRepresentation { path in
            guard let path else { return }
            _ = removexattr(path, name, 0)
        }
    }
}

//
//  FileOps.swift
//  ShrikeIO
//
//  Trash, restore, copy, move and rename for whole `ImageGroup`s (primary
//  + RAW + .xmp/.aae + Live Photo .mov).
//
//  Rules
//  -----
//  * Every operation acts on `group.allURLs`. Keep Both gives every file of
//    a group the same Finder-style " 2" suffix so the pair still matches.
//  * A group is all-or-nothing: if one companion fails, the files already
//    done for that group are put back, and the group is reported failed.
//    Other groups go on.
//  * A copy, and a move to another volume, write every file of the group
//    completely under hidden names in the destination first. Only then are
//    replaced files removed and the new ones renamed into place, and only
//    after the whole group is in place are the sources of a move deleted.
//  * Replace backs up every file it is about to remove (BackupStore), then
//    moves it to the Trash (or deletes it when the volume has no Trash —
//    the backup is the safety net). Undo puts it back. When a later step
//    fails the files are put back at once. One that can't be is named in the
//    failure and in `FileOpReceipt.notPutBack`, so Undo can try again, and
//    its backup is kept until then (never on the retention clock).
//  * A file is removed only while it is still the one that was looked at: an
//    old photo as it was when Replace was chosen, a source as it was when it
//    was copied, a landed file as this operation placed it. Everything from
//    the backup to the last delete of a group runs under `FileWorkGate`.
//    Some network disks change dates or file numbers on their own. A file that
//    does not look the same any more is still removed when another file has
//    exactly its content, every byte (`FileContent.isSpare`).
//  * Metadata follows the file: `MetadataStore.transfer(… mode: .move)` and
//    `BackupStore.rekey` for trash, restore, move and rename (so Revert to
//    Original keeps working); `transfer(… mode: .copy)` for copy. Finder
//    tags and the rating xattrs are on the file, so they travel with it.
//  * Shrike's own writes are reported through `FolderChangeSuppressing`
//    just before each file operation, so they don't come back as "removed
//    outside Shrike". A window passes its `WindowWatcherScope` (its own and
//    its paired window's watcher); other windows' watchers still report the
//    change. The default (every watcher) is only for callers with no window.
//  * After each operation a `FileOpsChange` is published on `changes()` and
//    as `FileOps.didChangeNotification`, so every window can update its
//    list at once.
//  * Copy / move run as an `AsyncThrowingStream<FileOpProgress, Error>`.
//    Every element carries the receipt so far. Cancelling the consuming
//    task stops after the current group; finished groups stay, and the last
//    element the consumer received is the receipt for Undo (a cancelled
//    consumer does not see a final `wasCancelled` element, and the group
//    that was running when the cancel landed can be missing from it).
//    A caller that needs the exact receipt passes a `TransferStop` and
//    calls `stop()` instead of cancelling: the group in flight finishes,
//    and the final element (`wasCancelled`) lists everything on disk. The
//    stream throws only when nothing can start (destination missing,
//    read-only, not writable).
//

import Foundation
import os
import ShrikeCore

// MARK: - Stop

/// Asks a running copy / move to stop after the group in flight, while the
/// consumer keeps reading (a cancelled consumer would lose the last element).
public final class TransferStop: Sendable {
    private let flag = OSAllocatedUnfairLock(initialState: false)
    public init() {}
    public func stop() { flag.withLock { $0 = true } }
    public var isStopped: Bool { flag.withLock { $0 } }
}

// MARK: - Errors

/// `indirect` only to keep the app small: it is passed on everywhere, and its largest case is a big one.
public indirect enum FileOpsError: Error, Sendable, Equatable {
    /// The file's volume has no Trash (SMB, some USB disks). → the permanent-delete alert,
    /// then `deleteImmediately` if the user agrees.
    case noTrash(volumeName: String, url: URL)
    case permissionDenied(URL)
    case notFound(URL)
    case readOnlyVolume(URL)
    case nameTaken(URL)
    case invalidName(RenameValidation)
    /// The destination (or, for Undo, the original) folder is gone.
    case destinationUnavailable(URL)
    /// Replace refused: the file that would be replaced couldn't be backed up.
    case backupFailed(URL, reason: String)
    /// The disk (or the user's quota on it) is full.
    case diskFull(URL)
    /// Anything else. `reason` is one plain sentence, ours or the system's.
    case io(URL, reason: String)
    /// `cause` stopped the operation, and what was already done could not be reversed completely:
    /// see `TransferLeftovers`.
    case notUndone(TransferLeftovers, cause: FileOpsError)
    /// Another app changed a file while it was being moved. The new place has the photo as it was copied,
    /// and these files were kept at the old place: nothing was deleted from the first changed one on. The
    /// photo is in `failures` AND in `items`, so Undo knows it.
    case changedDuringMove([URL])
    /// The same, but nothing changed: between two network disks a file is deleted only when there is a safety copy
    /// of it, and none could be made. `noRoom`: the startup disk is too full.
    case keptWithoutSafetyCopy([URL], noRoom: Bool)

    /// Another photo has the name of the one that was meant.
    package static func changed(_ url: URL) -> FileOpsError { .io(url, reason: "It was moved or changed meanwhile.") }

    /// The file or folder the error is about.
    public var url: URL {
        switch self {
        case .noTrash(_, let url), .permissionDenied(let url), .notFound(let url),
             .readOnlyVolume(let url), .nameTaken(let url), .destinationUnavailable(let url),
             .diskFull(let url), .backupFailed(let url, _), .io(let url, _):
            return url
        case .invalidName(let validation):
            if case .nameTaken(let url) = validation { return url }
            return URL(fileURLWithPath: "/")
        case .notUndone(_, let cause): return cause.url
        case .changedDuringMove(let kept), .keptWithoutSafetyCopy(let kept, _): return kept.first ?? URL(fileURLWithPath: "/")
        }
    }
}

/// What the user reads. `errorDescription` is a full sentence (two when something had to be left behind);
/// `failureReason` is the same thing as a phrase for after a colon: "Couldn't copy “a.jpg”: the disk is full".
extension FileOpsError: LocalizedError {
    /// True for a full disk, also when only the disk with the backups is full.
    public var isOutOfSpace: Bool {
        switch self {
        case .diskFull: return true
        case .backupFailed(_, let reason): return reason.hasPrefix("insufficientSpace(")   // our own case name
        case .notUndone(_, let cause): return cause.isOutOfSpace
        default: return false
        }
    }

    public var errorDescription: String? {
        let name = "“\(url.lastPathComponent)”"
        switch self {
        case .noTrash(let volume, _): return "The disk “\(volume)” has no Trash."
        case .permissionDenied: return "You don't have permission to change \(name)."
        case .notFound: return "\(name) no longer exists."
        case .readOnlyVolume: return "\(name) is on a read-only disk."
        case .nameTaken: return "A photo named \(name) already exists."
        case .invalidName(let problem): return problem.message ?? "The photo already has this name."
        case .destinationUnavailable: return "The folder \(name) is not available."
        case .backupFailed: return isOutOfSpace
            ? "\(name) was not replaced, because the disk with Shrike's backups is full."
            : "\(name) was not replaced, because Shrike could not back it up."
        case .keptWithoutSafetyCopy(let kept, let noRoom):
            return (noRoom ? "There was not enough free space on the startup disk for a safety copy" : "Shrike could not make a safety copy")
                + ", so \(Self.names(kept)) \(kept.count == 1 ? "is" : "are") now in both folders."
        case .diskFull: return "The disk is full."
        case .io(_, let reason): return reason.hasSuffix(".") ? reason : reason + "."
        case .notUndone(let left, let cause): return "\(cause.errorDescription ?? "") \(left.text)."
        case .changedDuringMove(let kept): return "The photo was changed while it was being moved. \(Self.names(kept)) \(kept.count == 1 ? "is" : "are") now in both folders."
        }
    }

    public var failureReason: String? {
        switch self {
        case .noTrash: return "the disk has no Trash"
        case .permissionDenied: return "you don't have permission"
        case .notFound: return "the file no longer exists"
        case .readOnlyVolume: return "the disk is read-only"
        case .nameTaken, .invalidName(.nameTaken): return "a photo with this name already exists"
        case .invalidName(let problem):
            switch problem {
            case .empty: return "the name is empty"
            case .tooLong: return "the name is too long"
            case .valid, .unchanged: return "the photo already has this name"
            default: return "the name can't be used"
            }
        case .destinationUnavailable: return "the folder is not available"
        case .backupFailed: return isOutOfSpace ? "the disk with Shrike's backups is full" : "Shrike could not back up the old photo"
        case .keptWithoutSafetyCopy(let kept, let noRoom):
            return (noRoom ? "there was not enough free space on the startup disk for a safety copy" : "Shrike could not make a safety copy")
                + ", so \(Self.names(kept)) \(kept.count == 1 ? "is" : "are") now in both folders"
        case .diskFull: return "the disk is full"
        case .io(_, let reason):
            // "The file couldn't be saved." -> "the file couldn't be saved"; "EXIF ..." keeps its capitals.
            var text = reason
            while text.hasSuffix(".") { text.removeLast() }
            guard let first = text.first, text.dropFirst().first?.isUppercase != true else { return text }
            return first.lowercased() + text.dropFirst()
        case .notUndone(let left, let cause): return "\(cause.failureReason ?? "it could not be undone"). \(left.text)"
        case .changedDuringMove(let kept): return "it was changed during the move, so \(Self.names(kept)) \(kept.count == 1 ? "is" : "are") now in both folders"
        }
    }

    /// “a”, “b” and “c”
    fileprivate static func names(_ urls: [URL]) -> String {
        let names = urls.map { "“\($0.lastPathComponent)”" }
        return names.count < 2 ? names.joined() : names.dropLast().joined(separator: ", ") + " and " + names[names.count - 1]
    }
}

/// What a copy, a move or its Undo had to leave in another state than before, by file.
public struct TransferLeftovers: Sendable, Equatable {
    /// Replaced files that could not be put back. Shrike's backups have a copy, kept until it is restored.
    public var inBackups: [URL] = []
    /// Replaced files that could not be put back and are still in the Trash.
    public var inTrash: [URL] = []
    /// Replaced files that could not be put back and of which no copy is left (the user emptied the
    /// Trash or deleted the backups meanwhile).
    public var withoutCopy: [URL] = []
    /// Files of the moved photo that are at the new place (`to`) and could not be moved back. Their
    /// rating and backups are with them.
    public var notMovedBack: [FileMove] = []
    /// Files of the photo that are at the new place (`to`) AND still at the old one: the copy could not, or
    /// must not, be taken back. The copies have the rating too.
    public var inBoth: [FileMove] = []

    public init() {}

    public var isEmpty: Bool {
        inBackups.isEmpty && inTrash.isEmpty && withoutCopy.isEmpty && notMovedBack.isEmpty && inBoth.isEmpty
    }

    public mutating func add(_ other: TransferLeftovers) {
        inBackups += other.inBackups
        inTrash += other.inTrash
        withoutCopy += other.withoutCopy
        notMovedBack += other.notMovedBack
        inBoth += other.inBoth
    }

    /// One or two short sentences for each kind, without the last period.
    var text: String {
        func line(_ urls: [URL], old: Bool = true, _ failed: String = "put back", one: String, many: String) -> String? {
            guard let last = urls.last else { return nil }
            let names = urls.map { "“\($0.lastPathComponent)”" }
            if urls.count == 1 { return "\(old ? "The old " : "")“\(last.lastPathComponent)” could not be \(failed). \(one)" }
            return "\(old ? "The old files " : "")\(names.dropLast().joined(separator: ", ")) and \(names[names.count - 1]) could not be \(failed). \(many)"
        }
        let folder = notMovedBack.first?.to.deletingLastPathComponent().lastPathComponent ?? ""
        let both = inBoth.isEmpty ? nil : "\(FileOpsError.names(inBoth.map(\.to))) \(inBoth.count == 1 ? "is" : "are") now in both folders"
        return [line(notMovedBack.map(\.to), old: false, "moved back", one: "It is now in “\(folder)”", many: "They are now in “\(folder)”"),
                both,
                line(inBackups, one: "A copy is in Shrike's backups", many: "Copies are in Shrike's backups"),
                line(inTrash, one: "It is in the Trash", many: "They are in the Trash"),
                line(withoutCopy, one: "There is no copy of it", many: "There are no copies of them")]
            .compactMap { $0 }.joined(separator: ". ")
    }
}

// MARK: - Rename validation

/// Result of `FileOps.validate(stem:for:)`. `message` is the line shown to the user.
public enum RenameValidation: Sendable, Equatable {
    case valid
    /// Same name as now: no message, Rename disabled.
    case unchanged
    case empty
    case invalidCharacters
    /// A line break, tab or other control character.
    case controlCharacters
    /// The name starts or ends with a space (Finder hides the difference; scripts break on it).
    case edgeSpace
    /// The name ends with a dot.
    case trailingDot
    /// `rename(_:backToEarlierStem:)` was given a name the photo never had.
    case notAnEarlierName
    case hidden
    case tooLong
    /// A file (or a companion's new name) already exists.
    case nameTaken(URL)

    public var isValid: Bool { self == .valid }

    /// The line shown under the field (nil for `.valid` / `.unchanged`).
    public var message: String? {
        switch self {
        case .valid, .unchanged: return nil
        case .empty: return "Enter a name."
        case .invalidCharacters: return "Names can't contain “/” or “:”."
        case .controlCharacters: return "Names can't contain line breaks or other hidden characters."
        case .edgeSpace: return "Names can't start or end with a space."
        case .trailingDot: return "Names can't end with a period."
        case .notAnEarlierName: return "This photo never had this name."
        case .hidden: return "Names starting with “.” are hidden. Choose another name."
        case .tooLong: return "This name is too long."
        case .nameTaken(let url): return "A file named “\(url.lastPathComponent)” already exists."
        }
    }
}

// MARK: - Receipts and progress

/// Counts the PHOTOS whose backup information could not be saved during one operation.
/// Used inside one actor method at a time, never shared across tasks.
final class LostBackups {
    var photos = 0
}

/// What `renameReporting` did.
public struct RenameResult: Sendable {
    public let group: ImageGroup
    /// The stem the photo had before this rename. `undoRename(_:)` needs nothing else.
    public let earlierStem: String
    /// Photos whose backup information could not be saved (Revert to Original may be missing for
    /// them after the next launch). 0 = all good.
    public let backupsNotSaved: Int
}

/// One file moved to the Trash.
public struct TrashedFile: Sendable, Equatable {
    public let original: URL
    /// Where it is now (`~/.Trash/…`, possibly renamed by the system).
    public let trashed: URL
}

public struct FileOpFailure: Sendable, Equatable {
    public let group: ImageGroup
    public let error: FileOpsError
}

/// What `trash` did, for Undo. `failures` lists groups that stayed put.
public struct TrashReceipt: Sendable, Equatable {
    public struct Item: Sendable, Equatable {
        public let group: ImageGroup
        public let files: [TrashedFile]
    }
    public let items: [Item]
    public let failures: [FileOpFailure]
    /// Photos whose backup information could not be saved by THIS operation.
    /// Read it once per operation: for a copy or move from the LAST `FileOpProgress.receipt`; for
    /// Trash and Put Back from the receipt or result returned. An Undo returns its own count (`undo`);
    /// never add the two, or a photo is counted twice.
    public var backupsNotSaved = 0

    /// Groups that did go to the Trash.
    public var trashedGroups: [ImageGroup] { items.map(\.group) }

    package func orError() throws(FileOpsError) -> TrashReceipt {
        if items.isEmpty, let first = failures.first { throw first.error }
        return self
    }
}

/// What `restore` put back.
public struct RestoreResult: Sendable, Equatable {
    /// One photo that came back.
    public struct Photo: Sendable, Equatable {
        /// As it was when it went to the Trash.
        public let source: ImageGroup
        /// As it is now: with a " 2" name when its own was taken meanwhile.
        public let now: ImageGroup
    }
    /// In receipt order, without the photos in `failures`: pair them by `source`, never by position.
    public let photos: [Photo]
    public var groups: [ImageGroup] { photos.map(\.now) }
    public let failures: [FileOpFailure]
    /// Photos whose backup information could not be saved by THIS operation.
    /// Read it once per operation: for a copy or move from the LAST `FileOpProgress.receipt`; for
    /// Trash and Put Back from the receipt or result returned. An Undo returns its own count (`undo`);
    /// never add the two, or a photo is counted twice.
    public var backupsNotSaved = 0
}

/// A destination file that Replace removed, and how to get it back.
public struct ReplacedFile: Sendable, Equatable {
    public let original: URL
    /// Set when it went to the Trash.
    public let trashed: URL?
    /// Set when BackupStore holds a copy.
    public let backup: BackupRecord?
    /// Replace on a volume with no Trash: the victim's backup chain was moved to this
    /// throw-away name, so the next photo at the path does not inherit it.
    /// Undo moves the chain back.
    var chainMovedTo: URL? = nil
    /// It was a symbolic link, deleted on a volume with no Trash: where it led to. It holds no photo, so
    /// there is no backup; Undo makes the link again.
    var linkTarget: String? = nil
    /// The file as it was when it was removed.
    var stamp: FileStamp? = nil
    /// Its rating and flag then, for a file that did not go to the Trash (there they follow the file).
    var stars: FileRecord? = nil
    /// Right after the new photo got the name: whoever read the name later has read the new one. Nil: none came.
    public internal(set) var landedAt: ReadMoment?
}

/// What a copy or move did, for Undo.
/// Which file is at a path: inode, size and modification time (lstat). Taken
/// right after a copy, so Undo can tell the copy from a different file that
/// now has the same name.
public struct FileStamp: Sendable, Hashable {
    func hasSizeAndDate(of other: FileStamp) -> Bool {
        size == other.size && modifiedSeconds == other.modifiedSeconds && modifiedNanoseconds == other.modifiedNanoseconds
    }

    public let inode: UInt64
    public let size: Int64
    public let modifiedSeconds: Int
    public let modifiedNanoseconds: Int

    public init?(of url: URL) {
        var st = stat()
        guard lstat(url.path, &st) == 0 else { return nil }
        inode = UInt64(st.st_ino)
        size = Int64(st.st_size)
        modifiedSeconds = Int(st.st_mtimespec.tv_sec)
        modifiedNanoseconds = Int(st.st_mtimespec.tv_nsec)
    }
}

/// The files of a photo as they are at this moment. Take it when a question about the photo opens, and pass
/// it on with the answer: `FileOps.deleteImmediately(_:asSeen:)`. One `lstat` per file.
public struct PhotoStamp: Sendable, Equatable {
    let files: [URL: FileStamp]
    /// Another photo has the name of the one that was checked: there is nothing to ask.
    package let isAnother: Bool

    public init(of group: ImageGroup) {
        var files: [URL: FileStamp] = [:]
        for url in group.allURLs { files[url] = FileStamp(of: url) }
        self.files = files
        isAnother = false
    }

    /// `checked`: the photo's own file, that was checked before. Nil: there was none, or not the right one.
    /// What has the name now is not part of the question then.
    package init(of group: ImageGroup, checked: FileStamp?) {
        var files = Self(of: group).files
        isAnother = files[group.primary].map { $0 != checked } ?? false
        files[group.primary] = checked
        self.files = files
    }
}

public struct FileOpReceipt: Sendable, Equatable {
    public enum Kind: Sendable, Hashable { case copy, move }

    public struct Item: Sendable, Equatable {
        /// The group before the operation.
        public let source: ImageGroup
        /// The new copy (copy) or the moved group (move).
        public let result: ImageGroup
        /// Destination files Replace removed to make room.
        public let replaced: [ReplacedFile]
        /// What each new file looked like when the copy or move finished. After a move to another
        /// disk also each old one, as it was copied: its date can be less exact there.
        public var stamps: [URL: FileStamp] = [:]
        /// Copies that came with the lock of their original. Any other lock is one the user put on.
        var locked: [URL] = []
        /// Files of a move that were NOT removed from the old place, because another app changed one of
        /// them meanwhile (`FileOpsError.changedDuringMove`). The photo is in both folders: a list that
        /// drops moved photos must keep this one. Empty for every normal copy and move.
        public var keptSources: [URL] = []
        /// `keptSources` stayed because there was no room on the startup disk for a safety copy, not because they
        /// changed. Only between two network disks (`FileOpsError.keptWithoutSafetyCopy`).
        public var isKeptForLackOfRoom = false
        /// Safety copies of the deleted sources, by source. Undo uses them when the moved file has vanished.
        var safetyCopies: [URL: BackupRecord] = [:]
    }

    public let kind: Kind
    public let destination: URL
    public let items: [Item]
    /// Files Replace removed for a photo that then failed, and that could not be put back. Their
    /// photos are in `failures`, not in `items`. `undo` tries to put them back again.
    public var notPutBack: [ReplacedFile] = []
    /// The disks that the photos came from and went to, each as its place in /Volumes, a line break
    /// and its own number: another disk can have the same name. Without those that have no number
    /// (network shares).
    var disks: [String] = []
    /// Photos whose backup information could not be saved by THIS operation.
    /// Read it once per operation: for a copy or move from the LAST `FileOpProgress.receipt`; for
    /// Trash and Put Back from the receipt or result returned. An Undo returns its own count (`undo`);
    /// never add the two, or a photo is counted twice.
    public var backupsNotSaved = 0

    /// Nothing for Undo to do.
    public var isEmpty: Bool { items.isEmpty && notPutBack.isEmpty }

    /// Destination files a Replace removed besides the clashing ones: other files with the same
    /// name stem (a RAW or sidecar next to the replaced JPEG), the same files `FileConflict.otherFilesReplaced`
    /// names. Counted over `items`, so a group whose Replace was rolled back, skipped
    /// or cancelled is not in it. On a volume without a Trash they are deleted (backup kept) and
    /// still counted. Read it from the LAST progress receipt, for the toast after the run.
    public var extraFilesTrashed: Int {
        items.reduce(0) { total, item in
            let own = Set(item.source.allURLs.map { $0.lastPathComponent.lowercased() })
            return total + item.replaced.filter { !own.contains($0.original.lastPathComponent.lowercased()) }.count
        }
    }
}

public enum FileOpSkipReason: Sendable, Hashable {
    /// The group is already in the destination folder (toast "… is already in …").
    case alreadyInFolder
    /// Name clash answered with Skip.
    case conflictSkipped
}

public struct FileOpSkip: Sendable, Equatable {
    public let group: ImageGroup
    public let reason: FileOpSkipReason
}

/// One step of a copy / move. The last element has `isFinished == true`.
public struct FileOpProgress: Sendable {
    /// Groups handled so far (done, skipped or failed).
    public let completed: Int
    public let total: Int
    /// Primary file name of the group being handled.
    public let currentName: String?
    public let bytesDone: Int64
    public let bytesTotal: Int64
    /// Everything done so far — valid for Undo even after a cancel.
    public let receipt: FileOpReceipt
    public let skipped: [FileOpSkip]
    public let failures: [FileOpFailure]
    public let isFinished: Bool
    /// The consuming task was cancelled; the remaining groups were not touched.
    public let wasCancelled: Bool

    /// The same step with more bytes done, while one photo is still being worked on.
    func with(bytesDone: Int64) -> FileOpProgress {
        FileOpProgress(completed: completed, total: total, currentName: currentName, bytesDone: bytesDone, bytesTotal: bytesTotal,
                       receipt: receipt, skipped: skipped, failures: failures, isFinished: isFinished, wasCancelled: wasCancelled)
    }

    public var fractionCompleted: Double {
        if bytesTotal > 0 { return Double(bytesDone) / Double(bytesTotal) }
        return total == 0 ? 1 : Double(completed) / Double(total)
    }
}

// MARK: - Conflicts

/// A name clash in the destination.
public struct FileConflict: Sendable, Equatable {
    /// The group being copied / moved.
    public let incoming: ImageGroup
    /// The destination files whose names clash, in `incoming.allURLs` order.
    public let existing: [URL]
    public let destinationFolder: URL
    /// Conflicts still waiting after this one ("Do this for the remaining 7
    /// conflicts" — show the checkbox only when > 0).
    public let remainingConflicts: Int
    /// How many of those `remainingConflicts` would, answered with Replace, also move other
    /// same-name files to the Trash (`otherFilesReplaced` is not empty for them).
    /// Read-only look-ahead made once when the first alert opens, over the destination as
    /// it is then: a later change (two incoming groups with the same stem) can make it differ by
    /// a little from what the run finally removes. Always <= `remainingConflicts`.
    public let remainingWithExtraFiles: Int

    /// For the UI's pure tests.
    package init(incoming: ImageGroup, existing: [URL], destinationFolder: URL, remainingConflicts: Int,
                 remainingWithExtraFiles: Int = 0) {
        self.incoming = incoming
        self.existing = existing
        self.destinationFolder = destinationFolder
        self.remainingConflicts = remainingConflicts
        self.remainingWithExtraFiles = min(max(0, remainingWithExtraFiles), max(0, remainingConflicts))
    }

    /// Files Replace would also move to the Trash: every other image,
    /// sidecar or movie in the destination with the same name stem as a
    /// clashing file (a RAW next to the JPEG being replaced). The conflict
    /// alert names them.
    public var otherFilesReplaced: [URL] {
        let all = FileOps.existingGroupFiles(matching: existing, in: destinationFolder)
        let clashing = Set(existing.map { $0.lastPathComponent.lowercased() })
        return all.filter { !clashing.contains($0.lastPathComponent.lowercased()) }
    }

    /// Every file Replace moves to the Trash besides the one the alert names: the other
    /// clashing files of the group (a RAW and a sidecar that clash too) and
    /// `otherFilesReplaced`. The alert lists them all, so it never says "the existing
    /// file" when more than one goes.
    public var allOtherFilesReplaced: [URL] {
        let primary = existingPrimary?.lastPathComponent.lowercased()
        let clashingOthers = existing.filter { $0.lastPathComponent.lowercased() != primary }
        return clashingOthers + otherFilesReplaced
    }

    /// The existing file that matches the incoming primary, if any.
    public var existingPrimary: URL? {
        existing.first { $0.lastPathComponent.caseInsensitiveCompare(incoming.primary.lastPathComponent) == .orderedSame }
            ?? existing.first
    }
}

public struct ConflictAnswer: Sendable, Equatable {
    public enum Action: Sendable, Hashable {
        /// Move the existing group to the Trash (after a backup), then write.
        case replace
        /// Finder-style " 2" suffix for every file of the incoming group.
        case keepBoth
        /// Leave this group where it is.
        case skip
    }
    public var action: Action
    /// "Do this for the remaining N conflicts".
    public var applyToRemaining: Bool

    public init(_ action: Action, applyToRemaining: Bool = false) {
        self.action = action
        self.applyToRemaining = applyToRemaining
    }

    public static let replace = ConflictAnswer(.replace)
    public static let keepBoth = ConflictAnswer(.keepBoth)
    public static let skip = ConflictAnswer(.skip)
}

/// How a copy / move handles a name clash.
public enum ConflictPolicy: Sendable {
    /// Ask for every clash (the UI shows the name-clash sheet; the closure may hop to
    /// the main actor). An answer with `applyToRemaining` is reused.
    case ask(@Sendable (FileConflict) async -> ConflictAnswer)
    /// Same answer for every clash, no questions.
    case always(ConflictAnswer.Action)
}

// MARK: - Change feed

public struct FileMove: Sendable, Hashable {
    public let from: URL
    public let to: URL
}

/// Published after every operation so lists update at once.
public struct FileOpsChange: Sendable {
    public enum Kind: Sendable, Hashable {
        case trash, restore, deleteImmediately, copy, move, rename, undoCopy, undoMove
    }
    public let kind: Kind
    /// Paths that no longer hold a file (trash, delete, undo of a copy, and
    /// destination files Replace removed).
    public let removed: [URL]
    /// Paths that now hold a new file (copy, restore, restored Replace victims).
    public let added: [URL]
    /// Same file, new path (move, rename, undo of a move).
    public let moved: [FileMove]
    /// Undo: everything that went wrong, the thrown error first. Photos that came back and are at the other
    /// place, too (`changedDuringMove`, `keptWithoutSafetyCopy`) come last: nothing is missing there.
    public var errors: [FileOpsError] = []
    /// Undo: photos whose backup information could not be saved, also when it throws.
    public var backupsNotSaved = 0
}

// MARK: - FileOps

public actor FileOps {

    /// Posted on the default center after every operation. `object` is the
    /// `FileOps` instance; `userInfo[FileOps.changeKey]` is the `FileOpsChange`.
    public static let didChangeNotification = Notification.Name("ShrikeFileOpsDidChange")
    public static let changeKey = "change"

    /// How long each watcher ignores a path after Shrike touches it.
    public static let ignoreWindow: Duration = .seconds(1)

    /// BackupReason used for files Replace removes.
    static let replaceBackupReason: BackupReason = .replace

    private let metadata: MetadataStore?
    private let backups: BackupStore?
    private let watchers: (any FolderChangeSuppressing)?
    private let trashItem: @Sendable (URL) throws -> URL
    /// Test seam for the file copy (a partial write, a late "file exists").
    private let copyFile: @Sendable (URL, URL) throws -> Void
    /// Test seam: whether a move is a plain rename (same volume) or a copy + delete.
    private let sameVolume: @Sendable (URL, URL) -> Bool
    /// Test seam: removes the source of a cross-volume move.
    private let removeFile: @Sendable (URL) throws -> Void
    /// Test seam: called right before the steps of a transfer that must be recoverable; may throw.
    enum TransferStep: Sendable { case removeOld, place, removeSource, putBack }
    private let checkpoint: (@Sendable (TransferStep, URL) throws -> Void)?
    /// Test seam: whether a file is on a network disk.
    private let isOnNetwork: @Sendable (URL) -> Bool
    /// Test seam: how much later a photo that is missing after a move between two network disks is looked for again.
    private let arrivalDelay: Duration
    private let broadcaster = ChangeBroadcaster()

    /// - Parameters:
    ///   - metadata: rating / flag store; nil skips metadata transfer.
    ///   - backups: used before Replace removes a file. When nil, Replace
    ///     still trashes (so Undo works) but refuses on a volume with no Trash.
    ///   - watchers: told to ignore Shrike's own writes. Defaults to every
    ///     live `FolderWatcher`; pass nil in tests.
    public init(
        metadata: MetadataStore? = nil,
        backups: BackupStore? = nil,
        watchers: (any FolderChangeSuppressing)? = FolderWatcherRegistry.shared
    ) {
        self.init(metadata: metadata, backups: backups, watchers: watchers,
                  trashItem: FileOps.systemTrash)
    }

    /// Test seam: `trashItem` replaces `FileManager.trashItem` (e.g. to
    /// simulate a volume without a Trash).
    init(
        metadata: MetadataStore?,
        backups: BackupStore?,
        watchers: (any FolderChangeSuppressing)?,
        trashItem: @escaping @Sendable (URL) throws -> URL
    ) {
        self.init(metadata: metadata, backups: backups, watchers: watchers, trashItem: trashItem,
                  copyFile: { try FileManager.default.copyItem(at: $0, to: $1) },
                  sameVolume: FileOps.onSameVolume)
    }

    /// Test seam: `copyFile` replaces the file copy (a partial write, a late "file exists").
    init(
        metadata: MetadataStore?,
        backups: BackupStore?,
        watchers: (any FolderChangeSuppressing)?,
        trashItem: @escaping @Sendable (URL) throws -> URL,
        copyFile: @escaping @Sendable (URL, URL) throws -> Void,
        sameVolume: @escaping @Sendable (URL, URL) -> Bool
    ) {
        self.init(metadata: metadata, backups: backups, watchers: watchers, trashItem: trashItem,
                  copyFile: copyFile, sameVolume: sameVolume,
                  removeFile: { try FileManager.default.removeItem(at: $0) })
    }

    init(
        metadata: MetadataStore?,
        backups: BackupStore?,
        watchers: (any FolderChangeSuppressing)?,
        trashItem: @escaping @Sendable (URL) throws -> URL,
        copyFile: @escaping @Sendable (URL, URL) throws -> Void,
        sameVolume: @escaping @Sendable (URL, URL) -> Bool,
        removeFile: @escaping @Sendable (URL) throws -> Void,
        checkpoint: (@Sendable (TransferStep, URL) throws -> Void)? = nil,
        isOnNetwork: @escaping @Sendable (URL) -> Bool = FileOps.isOnNetwork,
        arrivalDelay: Duration = .seconds(2)
    ) {
        self.isOnNetwork = isOnNetwork
        self.arrivalDelay = arrivalDelay
        self.removeFile = removeFile
        self.checkpoint = checkpoint
        self.metadata = metadata
        self.backups = backups
        self.watchers = watchers
        self.trashItem = trashItem
        self.copyFile = copyFile
        self.sameVolume = sameVolume
    }

    // MARK: Change feed

    /// A new stream of every change this instance makes. Any number of
    /// subscribers; each gets every change from the moment it subscribes.
    public nonisolated func changes() -> AsyncStream<FileOpsChange> {
        broadcaster.subscribe()
    }

    // MARK: - Trash

    /// Moves every file of each group to the Trash. Groups that fail stay
    /// put and are listed in `failures`. Throws only when no group could be
    /// trashed (so a one-item call gets a plain error, e.g. `.noTrash`).
    public func trash(_ groups: [ImageGroup], asSeen: [URL: FileStamp]? = nil) async throws -> TrashReceipt {
        try await trashEach(groups, asSeen: asSeen).orError()
    }

    /// The same for a selection: also when none of them went, each has its own reason. `asSeen`: the
    /// photos' own files as the user's window knows them. Any other file at a name stays there.
    public func trashEach(_ groups: [ImageGroup], asSeen: [URL: FileStamp]? = nil) async -> TrashReceipt {
        let work = ActiveWork.shared.begin(kind: .transfer, detail: "Move to Trash")
        defer { ActiveWork.shared.end(work) }
        await FileWorkGate.shared.enter(.trash, at: groups.first?.primary)
        defer { FileWorkGate.shared.leave() }
        return await trashUnderGate(groups, asSeen: asSeen)
    }

    package func trashUnderGate(_ groups: [ImageGroup], asSeen: [URL: FileStamp]? = nil) async -> TrashReceipt {
        var items: [TrashReceipt.Item] = []
        var failures: [FileOpFailure] = []
        let lost = LostBackups()
        for group in groups {
            do throws(FileOpsError) {
                // Here, not before the gate: a Replace may just have left it.
                if let asSeen, let now = FileStamp(of: group.primary), now != asSeen[group.primary] { throw .changed(group.primary) }
                let files = try trashGroup(group)
                items.append(.init(group: group, files: files))
            } catch {
                failures.append(.init(group: group, error: error))
            }
        }

        for item in items {
            for file in item.files { await rekey(file.original, file.trashed, lost) }
        }
        publish(.init(kind: .trash,
                      removed: items.flatMap { $0.files.map(\.original) }, added: [], moved: []))
        var receipt = TrashReceipt(items: items, failures: failures)
        receipt.backupsNotSaved = lost.photos
        return receipt
    }

    /// Puts trashed files back at their original paths. When a name was
    /// taken meanwhile, the whole group gets the same " 2" suffix.
    /// Throws only when nothing could be restored.
    public func restore(_ receipt: TrashReceipt) async throws -> RestoreResult {
        let work = ActiveWork.shared.begin(kind: .transfer, detail: "Put Back")
        defer { ActiveWork.shared.end(work) }
        await FileWorkGate.shared.enter(.putBack, at: receipt.items.first?.group.primary)
        defer { FileWorkGate.shared.leave() }
        return try await restoreUnderGate(receipt)
    }

    package func restoreUnderGate(_ receipt: TrashReceipt) async throws -> RestoreResult {
        var restored: [RestoreResult.Photo] = []
        var failures: [FileOpFailure] = []
        var moves: [FileMove] = []
        let lost = LostBackups()
        for item in receipt.items {
            do {
                let (group, done) = try restoreGroup(item)
                restored.append(.init(source: item.group, now: group))
                moves.append(contentsOf: done)
            } catch {
                failures.append(.init(group: item.group, error: error))
            }
        }
        if restored.isEmpty, let first = failures.first { throw first.error }

        for move in moves { await rekey(move.from, move.to, lost) }
        publish(.init(kind: .restore, removed: [], added: moves.map(\.to), moved: []))
        var result = RestoreResult(photos: restored, failures: failures)
        result.backupsNotSaved = lost.photos
        return result
    }

    /// Deletes every file of `group` for good. Only after the permanent-delete alert ("This
    /// volume doesn't have a Trash. Delete it now?"), and only the photo it was about: `seen` is `PhotoStamp(of: group)` from when it
    /// opened (after Shrike's own pending writes to the photo, a rotate for example, have finished). When
    /// one file was changed, was replaced by another one, or was not there then, NOTHING is deleted and it
    /// throws a `FileOpsError` with a text for the user. A file that is gone already is no problem.
    public func deleteImmediately(_ group: ImageGroup, asSeen seen: PhotoStamp) async throws {
        let work = ActiveWork.shared.begin(kind: .transfer, detail: "Delete")
        defer { ActiveWork.shared.end(work) }
        await FileWorkGate.shared.enter(.delete, at: group.primary)
        defer { FileWorkGate.shared.leave() }
        let fm = FileManager.default
        let present = group.allURLs.filter { Self.exists($0) }
        guard !present.isEmpty else { throw Self.notThere(group.primary) }
        for url in present { try Self.checkCanChange(url) }
        func isAsSeen(_ url: URL) -> Bool {
            seen.files[url] != nil && FileStamp(of: url) == seen.files[url]
        }
        if let other = present.first(where: { !isAsSeen($0) }) {
            throw FileOpsError.io(other, reason: "It changed after the question was asked, so nothing was deleted.")
        }
        suppress(present)
        var removed: [URL] = []
        var firstError: FileOpsError?
        let safety = await backups?.safetyCopies(ofPhotosAt: present) ?? []
        for url in present {
            FileWorkGate.shared.nowAt(url)
            // Once more right before its own delete: another app does not wait for us.
            guard isAsSeen(url) else {
                if firstError == nil, Self.exists(url) {
                    firstError = .io(url, reason: "It changed after the question was asked, so it was not deleted.")
                }
                continue
            }
            do {
                try fm.removeItem(at: url)
                removed.append(url)
            } catch {
                if Self.isAway(url) { removed.append(url) } else if firstError == nil { firstError = Self.map(error, url: url) }
            }
        }
        // The user wanted it gone, so nobody asks about it later.
        for copy in safety where removed.contains(where: { CanonicalPath.of($0) == copy.detachedFrom }) { await backups?.forget(copy) }
        if !removed.isEmpty {
            publish(.init(kind: .deleteImmediately, removed: removed, added: [], moved: []))
        }
        if let firstError { throw firstError }
    }

    // MARK: - Copy / move

    /// Copies each group (all its files) into `folder`.
    public nonisolated func copy(
        _ groups: [ImageGroup], to folder: URL, conflicts: ConflictPolicy, stop: TransferStop? = nil
    ) -> AsyncThrowingStream<FileOpProgress, any Error> {
        stream(.copy, groups, folder, conflicts, stop)
    }

    /// Moves each group (all its files) into `folder`. Same-volume moves
    /// are renames; cross-volume moves copy then delete (FileManager).
    public nonisolated func move(
        _ groups: [ImageGroup], to folder: URL, conflicts: ConflictPolicy, stop: TransferStop? = nil
    ) -> AsyncThrowingStream<FileOpProgress, any Error> {
        stream(.move, groups, folder, conflicts, stop)
    }

    /// Reverts a copy (the copies go to the Trash) or a move (the files go
    /// back to where they were), then puts back what Replace removed.
    /// Best effort over every item; throws the first problem, e.g.
    /// `.destinationUnavailable(originalFolder)` or `.notFound(trashedFile)`.
    /// Returns how many photos' backup information could not be saved by this Undo;
    /// 0 = all good. It is the Undo's own count: do not add it to the receipt's `backupsNotSaved`.
    public func undo(_ receipt: FileOpReceipt) async throws -> Int {
        let work = ActiveWork.shared.begin(kind: .transfer, detail: "Undo")
        defer { ActiveWork.shared.end(work) }
        let lost = LostBackups()
        let done = Undone()
        let target = Self.diskRoot(of: receipt.destination)
        // Nothing is tried, so that the same Undo can do it all when the disk is back.
        for root in Self.diskRoots(receipt.destination, receipt.items.map(\.source)) where Self.isAway(root, receipt.disks) {
            if receipt.kind == .move || root == target { throw Self.notConnected(root, receipt.destination) }
            done.isSourceAway = true
        }
        // One listing for all of them.
        let gone = receipt.kind == .move ? await goneFromFolders(receipt.items.filter { !$0.safetyCopies.isEmpty }.flatMap(\.result.allURLs)) : []
        var turns = Self.shownNameTurns
        for item in receipt.items.reversed() {
            // Pulled out meanwhile: nothing is known of this photo, and its old one stays as it is.
            if Self.isPulled(target, receipt.disks, done, item.result.primary) { continue }
            var staged: [StagedFile] = []
            var doomed: [(file: URL, stays: URL)] = []
            if receipt.kind == .copy {
                doomed = zip(item.result.allURLs, item.source.allURLs).filter { !Self.isAway($0.0) && !Self.isAway($0.1) }.map { (file: $0.0, stays: $0.1) }
            } else {
                if await bringBackVanished(item, gone, done, lost) { continue }
                do {
                    try await Self.waitForNames(item.source.allURLs, &turns)
                    staged = try stageBack(item)
                    doomed = staged.filter { $0.temp != nil }.map { (file: $0.from, stays: $0.to) }
                    // Of a RAW and its JPEG one can be gone. (The same place twice: it never moved.)
                    let missing = zip(item.result.allURLs, item.source.allURLs).first { $0.0 != $0.1 && Self.isAway($0.0) && Self.isAway($0.1) }
                    if let missing { done.errors.append(.notFound(missing.0)) }
                } catch {        // the long copy: before the gate
                    let error = Self.map(error, url: item.result.primary)
                    guard Self.isGone(item) else { done.errors.append(error); continue }       // the Move stands
                    await FileWorkGate.shared.enter(.undo, at: item.result.primary)
                    defer { FileWorkGate.shared.leave() }
                    await putOldBack(item, error, done, lost)
                    continue
                }
            }
            let before = done.deletedWithCopy.count
            await undoItem(item, receipt.kind, staged, await safetyCopies(doomed), done, lost)
            await backups?.landed(done.deletedWithCopy[before...].compactMap(\.record))
        }
        await lookAgain(done.deletedWithCopy, done)
        if !receipt.notPutBack.isEmpty {
            await FileWorkGate.shared.enter(.undo, at: receipt.notPutBack.first?.original)
            defer { FileWorkGate.shared.leave() }
            let back = await putBack(receipt.notPutBack, lost)
            done.added.append(contentsOf: back.restored)
            if let error = back.undoError { done.errors.append(error) }
        }

        let errors = done.errors + done.kept
        publish(.init(kind: receipt.kind == .copy ? .undoCopy : .undoMove,
                      removed: done.removed, added: done.added, moved: done.moved, errors: errors, backupsNotSaved: lost.photos))
        if let error = errors.first { throw error }
        return lost.photos
    }

    @inline(never)
    private static func isPulled(_ disk: String?, _ disks: [String], _ done: Undone, _ photo: URL) -> Bool {
        guard let disk, isAway(disk, disks) else { return false }
        done.errors.append(notConnected(disk, photo))
        return true
    }

    /// Nothing of the photo is at the place it was copied or moved to.
    private static func isGone(_ item: FileOpReceipt.Item) -> Bool { item.result.allURLs.allSatisfy(isAway) }

    /// What Replace took away for `item` comes back where its name is free, and is held where it is not.
    /// `error`: why the rest of this item failed. Call it under the gate.
    private func putOldBack(_ item: FileOpReceipt.Item, _ error: FileOpsError?, _ done: Undone, _ lost: LostBackups) async {
        let back = await putBack(item.replaced, lost)
        for file in item.replaced where file.trashed == nil && back.restored.contains(file.original) {
            if let was = file.stamp, let now = FileStamp(of: file.original) { done.rewritten[file.original] = (was, now) }
        }
        done.added.append(contentsOf: back.restored)
        guard let error else {
            if let error = back.undoError { done.errors.append(error) }
            return
        }
        // Why it failed, and where the old photo is that can't come back.
        var left = back.leftovers, cause = error
        if case .notUndone(let half, let inner) = error { left.add(half); cause = inner }
        // "It no longer exists" does not say how the old photo comes back.
        if case .notFound = cause, let shown = left.inBackups.first(where: Self.isLeftover) { cause = Self.stillShown(shown, Self.useKeptPhotos) }
        done.errors.append(left.isEmpty ? error : .notUndone(left, cause: cause))
    }

    /// What one `undo` has done so far. Used inside one actor method at a time.
    private final class Undone {
        var errors: [FileOpsError] = []
        /// The disk with the originals of a Copy is away: what is at their place is on another disk.
        var isSourceAway = false
        /// Nothing is missing there, so they must not hide an error.
        var kept: [FileOpsError] = []
        var removed: [URL] = []
        var added: [URL] = []
        var moved: [FileMove] = []
        /// Deleted between two network disks, each with its safety copy.
        var deletedWithCopy: [SafetyCopy] = []
        /// Files this Undo wrote back from the backups: the same content, but a new file on the disk. An
        /// earlier item that copied that very file finds its new stamp here.
        var rewritten: [URL: (was: FileStamp, now: FileStamp)] = [:]
    }

    private func undoItem(_ item: FileOpReceipt.Item, _ kind: FileOpReceipt.Kind, _ staged: [StagedFile],
                          _ prepared: SafetyCopies, _ done: Undone, _ lost: LostBackups) async {
        await FileWorkGate.shared.enter(.undo, at: item.result.primary)
        defer { FileWorkGate.shared.leave() }
        var itemError: FileOpsError?
        let safety = await file(prepared, guarding: kind == .copy ? \.stays : \.file)
        done.deletedWithCopy += safety.copies
        do {
            switch kind {
            case .copy:
                let copies = item.result.allURLs.filter { !Self.isAway($0) }
                suppress(copies)
                for url in copies {
                    let lock = Self.unlockCopy(url, of: item)
                    defer { Self.relock(url, lock) }           // only when it is still there
                    if let trashed = try? trashItem(url) {
                        await rekey(url, trashed, lost)
                    } else if !safety.isComplete, isUnproven(url, item.source.primary) {
                        itemError = itemError ?? .io(url, reason: safety.problem == .noRoom
                            ? "There was not enough free space on the startup disk for a safety copy, so it was left in place."
                            : "Shrike could not make a safety copy, so it was left in place.")
                        continue
                    } else {
                        // No Trash here, so removing is permanent: only delete the
                        // very file the copy made (same inode, size and time). A
                        // different or edited file with that name stays.
                        let copied = item.stamps[url]
                        let expected = done.rewritten[url].flatMap { $0.was == copied ? $0.now : nil } ?? copied
                        let original = zip(item.result.allURLs, item.source.allURLs).first { $0.0 == url }?.1
                        guard let original, !done.isSourceAway, Self.isProven(original) else {
                            itemError = itemError ?? .io(url, reason: "The original \(original.map(Self.isAway) != false ? "is gone" : "can't be read"), so the copy was left in place.")
                            continue
                        }
                        // Not the file as it was: an earlier Undo wrote it back, or a network disk touched it.
                        // With exactly the content of its original nothing goes with it.
                        guard (expected != nil && FileStamp(of: url) == expected)
                                || FileContent.isSpare(url, copyOf: original) else {
                            itemError = itemError ?? .io(url, reason: "It \(Self.exists(url) ? "changed after it was copied" : "can't be read"), so it was left in place.")
                            continue
                        }
                        do { try removeFile(url) } catch {
                            if !Self.isAway(url) { throw Self.lockedError(url) ?? Self.map(error, url: url) }
                        }
                    }
                    done.removed.append(url)
                }
                try checkArrival(of: safety)
            case .move:
                var staged = staged
                await announce(staged)
                try checkSources(&staged)
                let landed = try land(.move, &staged, keepingSources: !safety.isComplete)
                try checkArrival(of: safety)
                for m in landed.moves {
                    await rekey(m.from, m.to, lost)
                    // The version that stays has the stars, too. The history is the one of the photo that is back.
                    if landed.kept.contains(m.from) { await copyMetadata(m.to, m.from) }
                }
                done.moved.append(contentsOf: landed.moves)
                if !landed.kept.isEmpty { done.kept.append(safety.whyKept(landed.kept)) }
            }
        } catch {
            removeTemps(of: staged)
            await didNotArrive(staged)
            var error = Self.map(error, url: item.result.primary)
            let gone = await bringBack(safety, toOther: kind == .copy).map(\.original)
            if !gone.isEmpty {
                var left = TransferLeftovers()
                left.inBackups = gone
                error = .notUndone(left, cause: error)
            }
            if case .notUndone(let left, _) = error {
                for m in left.notMovedBack { await rekey(m.from, m.to, lost) }
                for m in left.inBoth { await copyMetadata(m.from, m.to) }
                done.moved.append(contentsOf: left.notMovedBack)
                done.added.append(contentsOf: left.inBoth.map(\.to))
            }
            // A moved photo that is still there: the Move stands, with the old photo as after every Replace.
            guard kind == .copy || Self.isGone(item) else { done.errors.append(error); return }
            itemError = error
        }
        await putOldBack(item, itemError, done, lost)
    }

    // MARK: - Rename

    /// Checks a new stem for `group`. Synchronous and
    /// cheap: call it on every keystroke. The extension is never part of
    /// the input — it can't be changed here.
    public nonisolated func validate(stem: String, for group: ImageGroup) -> RenameValidation {
        Self.validate(stem: stem, for: group)
    }

    /// Renames every file of `group` to `toStem` + its own extension. Any
    /// failure puts the already-renamed files back and throws. A case-only
    /// change is done in two steps. Returns the renamed group. Undo is a
    /// rename back to the old stem.
    public func rename(_ group: ImageGroup, toStem newStem: String) async throws -> ImageGroup {
        try await renameReporting(group, toStem: newStem).group
    }

    /// Puts a group back to a name it HAD before (Undo of a rename, put-back after a failed Batch
    /// rename). The name already exists on disk as a real name, so the shape rules that police what
    /// a user types (a leading ".", a space or period at the end, a line break) do not apply. The
    /// rules the file system itself cannot take still do: an empty name, "/" and NUL; so do
    /// "name taken" and "too long".
    public func rename(_ group: ImageGroup, backToEarlierStem earlierStem: String) async throws -> ImageGroup {
        // Only a name this file really had: typed text can never pass through here.
        guard earlierStems[Self.canonicalPath(group.primary)]?.contains(earlierStem) == true else {
            throw FileOpsError.invalidName(.notAnEarlierName)
        }
        return try await renameCore(group, toStem: earlierStem, relaxed: true).group
    }

    /// Like `rename(_:toStem:)`, and says how many photos' backup information could not be saved
    /// (`backupsNotSaved`: for THIS rename only).
    public func renameReporting(_ group: ImageGroup, toStem newStem: String) async throws -> RenameResult {
        try await renameCore(group, toStem: newStem, relaxed: false)
    }

    /// For Shrike's own renames inside the package (Batch moving a photo aside, putting it back,
    /// Batch Undo): same relaxed rules as `rename(_:backToEarlierStem:)`; `relaxed: false` is the
    /// strict path.
    package func renameReporting(_ group: ImageGroup, toStem newStem: String, relaxed: Bool) async throws -> RenameResult {
        try await renameCore(group, toStem: newStem, relaxed: relaxed, remember: false)
    }

    /// Undo of a rename from its own result: back to `result.earlierStem` with the relaxed rules, no
    /// memory needed.
    public func undoRename(_ result: RenameResult) async throws -> RenameResult {
        try await renameCore(result.group, toStem: result.earlierStem, relaxed: true, remember: false)
    }

    /// The names this instance renamed files away from by hand, by the canonical path of the renamed
    /// primary. A plain `rename` back to exactly that stem is an Undo and takes the relaxed rules,
    /// so the viewer's and browser's Undo need no special call. No size limit: it grows
    /// only with the user's own renames (Batch and recovery do not remember), and no file may be
    /// un-undoable because of a cache size.
    private var earlierStems: [String: Set<String>] = [:]

    private func rememberEarlierStem(_ oldStem: String, for renamedPrimary: URL) {
        let key = Self.canonicalPath(renamedPrimary)
        // A SET: after a -> b -> c, the file at b.jpg came from "a" and, by the first Undo, is
        // also the target of "c" going back; both Undos must stay accepted.
        earlierStems[key, default: []].insert(oldStem)
    }

    private func renameCore(_ group: ImageGroup, toStem newStem: String, relaxed: Bool, remember: Bool = true) async throws -> RenameResult {
        await FileWorkGate.shared.enter(.rename, at: group.primary)
        defer { FileWorkGate.shared.leave() }
        return try await renameUnderGate(group, toStem: newStem, relaxed: relaxed, remember: remember)
    }

    package func renameUnderGate(_ group: ImageGroup, toStem newStem: String, relaxed: Bool, remember: Bool = false) async throws -> RenameResult {
        let lost = LostBackups()
        let work = ActiveWork.shared.begin(kind: .transfer, detail: "Rename")
        defer { ActiveWork.shared.end(work) }
        let isUndo = earlierStems[Self.canonicalPath(group.primary)]?.contains(newStem) == true
        let validation = Self.validate(stem: newStem, for: group, checkFormat: !(relaxed || isUndo))
        guard validation == .valid else { throw FileOpsError.invalidName(validation) }

        let oldStem = Self.stem(of: group)
        let pairs = group.allURLs.map { url in
            FileMove(from: url, to: url.deletingLastPathComponent()
                .appendingPathComponent(Self.renamed(url.lastPathComponent, oldStem: oldStem, newStem: newStem)))
        }.filter { Self.exists($0.from) }
        guard !pairs.isEmpty else { throw Self.notThere(group.primary) }
        for pair in pairs {
            if let error = Self.lockedError(pair.from) { throw error }
            // Away from such a name is the way out: below, Shrike looks where the file is.
            if Self.isTooLongThere(pair.to) { throw FileOpsError.invalidName(.tooLong) }
        }

        suppress(pairs.flatMap { [$0.from, $0.to] })
        var done: [FileMove] = []
        for pair in pairs {
            let was = FileStamp(of: pair.from)
            do {
                try Self.moveFile(from: pair.from, to: pair.to)
            } catch {
                // The disk reports an error and did it: the very file has the new name, and nothing the old one.
                guard Self.isTooLongThere(pair.from), Self.isAway(pair.from), Self.isProven(pair.to),
                      let was, FileStamp(of: pair.to)?.hasSizeAndDate(of: was) == true else {
                    var stuck: [FileMove] = []
                    for d in done.reversed() {
                        try? Self.moveFile(from: d.to, to: d.from)
                        guard Self.isAway(d.from), Self.exists(d.to) else { continue }
                        await rekey(d.from, d.to, lost)                 // it stays there, with its history
                        stuck.append(d)
                    }
                    let mapped = Self.map(error, url: pair.from)
                    guard !stuck.isEmpty else { throw mapped }
                    publish(.init(kind: .rename, removed: [], added: [], moved: stuck))
                    let now = stuck.map { "“\($0.from.lastPathComponent)” is now “\($0.to.lastPathComponent)”." }.joined(separator: " ")
                    throw FileOpsError.io(pair.from, reason: "\(mapped.errorDescription ?? "") \(now)")
                }
            }
            done.append(pair)
        }
        for pair in done { await rekey(pair.from, pair.to, lost) }
        publish(.init(kind: .rename, removed: [], added: [], moved: done))

        let map = Dictionary(uniqueKeysWithValues: done.map { ($0.from, $0.to) })
        let renamedGroup = Self.mapGroup(group) { map[$0] ?? $0.deletingLastPathComponent()
            .appendingPathComponent(Self.renamed($0.lastPathComponent, oldStem: oldStem, newStem: newStem)) }
        if remember { rememberEarlierStem(oldStem, for: renamedGroup.primary) }
        return RenameResult(group: renamedGroup, earlierStem: oldStem, backupsNotSaved: lost.photos)
    }

    // MARK: - Recovery after a crash

    /// Call once per launch, after the services exist and off the launch path (the slot of the 10 s
    /// backup clean-up). Puts photos that a cut-off rename left under a temporary name back under
    /// their old name AND moves their backup chain, its guards and their metadata with them, with the
    /// same bookkeeping a normal rename does. A photo whose old name is taken again stays
    /// where it is and is listed in `needsAttention` (its chain is filed under the temporary path,
    /// where its file is, so nothing is lost); the journal entry stays until it is solved or
    /// `RenameJournal.shared.dismiss(_:)`. An entry is ended only after its bookkeeping moved, so a
    /// crash between the rename back and the bookkeeping is finished at the next launch.
    public func recoverRenames() async -> RenameRecovery {
        let report = await recoverRenames(journal: .shared, startedBefore: RenameJournal.processStart)
        await settleSafetyCopies(comparing: nil)
        return report
    }

    /// The photo is no longer under `temp`, but its history (backup chain, rating) may still be filed
    /// there. Gives it to the file at `final` or at `original` ONLY when that file has no history of
    /// its own and the chain's stamp proves it is the same photo; otherwise nothing at the candidate is
    /// touched, the chain is put aside under the retention clock and counted in `historyNotRestored`.
    /// A rating with no chain has no proof either, so it stays at the temp path (an orphan row,
    /// harmless). With no stamp there is no proof: when in doubt, do not attach.
    private func settleOrphanedHistory(temp: URL, original: URL, final: URL?, _ lost: LostBackups,
                                       _ report: inout RenameRecovery) async {
        let hasChain: Bool = if let backups { await !backups.records(for: temp).isEmpty } else { false }
        let hasRating: Bool = if let metadata { await Self.hasRow(metadata, temp) } else { false }
        guard hasChain || hasRating else { return }                      // nothing is filed there: done
        var maybeAlive: URL?            // the first candidate whose file may be the photo (proof or no proof)
        for candidate in [final, original].compactMap({ $0 }) where Self.exists(candidate) {
            let stamp: Bool? = if hasChain, let backups { await backups.chainStampMatches(chainAt: temp, file: candidate) } else { nil }
            if stamp == false { continue }                                  // proof of a different photo
            if stamp == true, hasChain, let backups,
               await backups.records(for: candidate).isEmpty,
               await !hasMetadataRow(candidate) {
                await rekey(temp, candidate, lost)                           // proven, and nothing of its own there
                return
            }
            if maybeAlive == nil { maybeAlive = candidate }
        }
        if hasChain, let backups {
            // No proof and the photo may be alive at a candidate (every chain written by 0.2.32 has no
            // stamp): guard the history by that path, so it stays as long as a file is there and follows
            // the path through later renames. Nothing is attached, the candidate's own history, Revert and
            // metadata are untouched. Only when no candidate can be the photo, the clock.
            let parked = if let maybeAlive { await backups.detach(chainAt: temp, guarding: maybeAlive) }
                         else { await backups.parkWithClock(chainAt: temp) }
            if parked.failed > 0 { lost.photos += 1 }
        }
        report.historyNotRestored += 1
    }

    private func hasMetadataRow(_ url: URL) async -> Bool {
        guard let metadata else { return false }
        return await Self.hasRow(metadata, url)
    }

    private static func hasRow(_ metadata: MetadataStore, _ url: URL) async -> Bool {
        guard let record = await metadata.records(for: [url])[url] else { return false }
        return record.rating != 0 || record.flagged
    }

    func recoverRenames(journal: RenameJournal, startedBefore: Date) async -> RenameRecovery {
        let work = ActiveWork.shared.begin(kind: .transfer, detail: "Recovering renames")
        defer { ActiveWork.shared.end(work) }
        await FileWorkGate.shared.enter(.recovery)
        defer { FileWorkGate.shared.leave() }
        await backups?.settleHeldUnderGate()
        let lost = LostBackups()
        var report = RenameRecovery()
        var restoredMoves: [FileMove] = []
        for entry in journal.eligibleEntries(startedBefore: startedBefore) {
            var open = false
            for move in entry.moves {
                let temp = URL(fileURLWithPath: move.temporary), original = URL(fileURLWithPath: move.original)
                if Self.exists(temp) {
                    if !Self.exists(original) {
                        suppress([temp, original])
                        if (try? Self.renameExclusive(from: temp, to: original)) != nil {
                            await rekey(temp, original, lost)      // the same bookkeeping as renameCore
                            report.restored.append(original)
                            restoredMoves.append(FileMove(from: temp, to: original))
                            continue
                        }
                    }
                    report.needsAttention.append((entry.id, original, temp))
                    open = true
                } else if Self.isDirectory(temp.deletingLastPathComponent()) {
                    // Nothing under the temp name. A crash may have come between the rename back and
                    // the bookkeeping, but the file at the old name can also be a DIFFERENT photo (Batch
                    // moves a photo aside because another photo takes its name). History is attached only
                    // with proof.
                    await settleOrphanedHistory(temp: temp, original: original,
                                                final: move.final.map { URL(fileURLWithPath: $0) }, lost, &report)
                } else {
                    open = true                                     // an unplugged disk: keep the entry
                }
            }
            if !open { journal.end(entry.id) }
        }
        publish(.init(kind: .rename, removed: [], added: [], moved: restoredMoves))
        report.backupsNotSaved = lost.photos
        return report
    }

    // MARK: - Trash internals

    private func trashGroup(_ group: ImageGroup) throws(FileOpsError) -> [TrashedFile] {
        let present = group.allURLs.filter { Self.exists($0) }
        guard !present.isEmpty else { throw Self.notThere(group.primary) }
        if Self.isReadOnlyVolume(present[0]) { throw .readOnlyVolume(present[0]) }

        suppress(present)
        var done: [TrashedFile] = []
        for url in present {
            FileWorkGate.shared.nowAt(url)
            do {
                let trashed = try trashItem(url)
                done.append(TrashedFile(original: url, trashed: trashed))
            } catch {
                // All or nothing per group: put back what already went.
                for file in done.reversed() {
                    try? FileManager.default.moveItem(at: file.trashed, to: file.original)
                }
                let mapped = Self.map(error, url: url, trashing: true)
                if case .permissionDenied = mapped, let locked = Self.lockedError(url) { throw locked }
                throw mapped
            }
        }
        return done
    }

    private func restoreGroup(_ item: TrashReceipt.Item) throws(FileOpsError) -> (ImageGroup, [FileMove]) {
        guard let first = item.files.first else { throw .notFound(item.group.primary) }
        let folder = first.original.deletingLastPathComponent()
        // First: a disk that is away has its Trash with it.
        guard Self.isDirectory(folder) else { throw Self.unavailable(folder) }
        if let gone = item.files.first(where: { !Self.exists($0.trashed) }) {
            throw .notFound(gone.original)
        }

        let names = item.files.map(\.original.lastPathComponent)
        let stem = Self.stem(of: item.group)
        let targetNames = Self.freeNames(for: names, stem: stem, in: folder)
        let pairs = zip(item.files, targetNames).map {
            FileMove(from: $0.trashed, to: folder.appendingPathComponent($1))
        }
        suppress(pairs.map(\.to))
        var done: [FileMove] = []
        for pair in pairs {
            do {
                try FileManager.default.moveItem(at: pair.from, to: pair.to)
                done.append(pair)
            } catch {
                for d in done.reversed() { try? FileManager.default.moveItem(at: d.to, to: d.from) }
                throw Self.map(error, url: pair.to)
            }
        }
        let originals = Dictionary(uniqueKeysWithValues: zip(item.files.map(\.original), pairs.map(\.to)))
        let group = Self.mapGroup(item.group) { originals[$0] ?? $0 }
        return (group, done)
    }

    // MARK: - Copy / move internals

    private nonisolated func stream(
        _ kind: FileOpReceipt.Kind, _ groups: [ImageGroup], _ folder: URL, _ policy: ConflictPolicy,
        _ stop: TransferStop?
    ) -> AsyncThrowingStream<FileOpProgress, any Error> {
        AsyncThrowingStream { continuation in
            // Opened here, before the task starts, so there is no gap; closed when the task ends.
            let work = ActiveWork.shared.begin(
                kind: .transfer, detail: (kind == .copy ? "Copy " : "Move ") + "\(groups.count) photo(s)")
            let task = Task {
                defer { ActiveWork.shared.end(work) }
                do {
                    try await self.transfer(kind, groups, folder, policy, stop) { continuation.yield($0) }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    private func transfer(
        _ kind: FileOpReceipt.Kind,
        _ groups: [ImageGroup],
        _ folderIn: URL,
        _ policy: ConflictPolicy,
        _ stop: TransferStop?,
        yield: @escaping @Sendable (FileOpProgress) -> Void
    ) async throws {
        let folder = folderIn.standardizedFileURL
        guard Self.isDirectory(folder) else { throw FileOpsError.destinationUnavailable(folderIn) }
        if Self.isReadOnlyVolume(folder) { throw FileOpsError.readOnlyVolume(folderIn) }
        guard FileManager.default.isWritableFile(atPath: folder.path) else {
            throw FileOpsError.permissionDenied(folderIn)
        }

        // Pre-pass: sizes and which groups clash (for "remaining N").
        let sizes = groups.map { $0.allURLs.reduce(Int64(0)) { $0 + Self.fileSize($1) } }
        let bytesTotal = sizes.reduce(0, +)
        let destPath = Self.canonicalPath(folder)
        let clashing: [Bool] = groups.map { group in
            Self.canonicalPath(group.primary.deletingLastPathComponent()) != destPath
                && group.allURLs.contains { Self.exists(folder.appendingPathComponent($0.lastPathComponent)) }
        }
        var pendingConflicts = clashing.filter { $0 }.count

        let lost = LostBackups()
        var items: [FileOpReceipt.Item] = []
        var skipped: [FileOpSkip] = []
        var failures: [FileOpFailure] = []
        var bytesDone: Int64 = 0
        var sticky: ConflictAnswer.Action?
        var removedByReplace: [URL] = []
        var notPutBack: [ReplacedFile] = []
        var stranded: [FileMove] = []       // files of a failed move that are at the new place
        var leftCopies: [URL] = []          // copies of a failed photo that stay there
        var inBoth = 0                      // photos in `items` AND in `failures`
        var cancelled = false
        var extrasAhead: [Int]?
        /// Indexes after `from` of clashing groups that Replace would take extra files for.
        /// One directory listing; nothing is written.
        func lookAheadExtras(after from: Int) -> [Int] {
            // One listing and one index (stem key -> lower-cased names), so the cost is linear in
            // the folder, not clashes x files. Same rule as `existingGroupFiles`.
            var index: [String: [String]] = [:]
            for entry in (try? FileManager.default.contentsOfDirectory(
                at: folder, includingPropertiesForKeys: nil, options: [])) ?? []
            where ImageFormat.isFolderScanCandidate(entry) {
                index[Self.groupKey(entry.lastPathComponent), default: []].append(entry.lastPathComponent.lowercased())
            }
            var result: [Int] = []
            for j in groups.indices where j > from && clashing[j] {
                let clashes = groups[j].allURLs.map { folder.appendingPathComponent($0.lastPathComponent) }
                    .filter { Self.exists($0) }
                guard !clashes.isEmpty else { continue }
                let own = Set(clashes.map { $0.lastPathComponent.lowercased() })
                let keys = Set(clashes.map { Self.groupKey($0.lastPathComponent) })
                if keys.contains(where: { key in (index[key] ?? []).contains { !own.contains($0) } }) {
                    result.append(j)
                }
            }
            return result
        }
        func stopRequested() -> Bool { Task.isCancelled || stop?.isStopped == true }
        var disks: [String] = []
        for root in Self.diskRoots(folder, groups) { if let number = Self.diskNumber(root) { disks.append(root + "\n" + number) } }

        func progress(_ completed: Int, current: String?, finished: Bool) -> FileOpProgress {
            var receipt = FileOpReceipt(kind: kind, destination: folder, items: items)
            receipt.backupsNotSaved = lost.photos
            receipt.notPutBack = notPutBack
            receipt.disks = disks
            return FileOpProgress(
                completed: completed, total: groups.count, currentName: current,
                bytesDone: bytesDone, bytesTotal: bytesTotal,
                receipt: receipt,
                skipped: skipped, failures: failures,
                isFinished: finished, wasCancelled: cancelled)
        }

        yield(progress(0, current: groups.first?.primary.lastPathComponent, finished: false))
        // Room first: the safety copies of earlier moves.
        if kind == .move, let first = groups.first?.primary, isUnproven(first, folder.appendingPathComponent(first.lastPathComponent)) {
            var goOn: (@Sendable () -> Bool)?
            if backups?.hasRoom(for: bytesTotal) == false { goOn = { !Task.isCancelled && stop?.isStopped != true } }
            await settleSafetyCopies(comparing: goOn)
        }

        for (index, group) in groups.enumerated() {
            if stopRequested() { cancelled = true; break }
            #if DEBUG
            let debugDelay = Self.debugPerFileDelay.withLock { $0 }
            if debugDelay > 0 {
                try? await Task.sleep(for: .seconds(debugDelay))
                if stopRequested() { cancelled = true; break }
            }
            #endif
            defer { bytesDone += sizes[index] }

            if Self.canonicalPath(group.primary.deletingLastPathComponent()) == destPath {
                skipped.append(.init(group: group, reason: .alreadyInFolder))
                yield(progress(index + 1, current: group.primary.lastPathComponent, finished: false))
                continue
            }

            var targets = group.allURLs.map { folder.appendingPathComponent($0.lastPathComponent) }
            var victims: [Victim] = []
            let clashes = targets.filter { Self.exists($0) }

            if !clashes.isEmpty {
                pendingConflicts -= 1
                // The old files as they are now, before the question: a photo that shows up at the name
                // while the question is open or while the new photo is copied is not one the user agreed
                // to replace.
                func existing() -> [Victim] {
                    Self.existingGroupFiles(matching: clashes, in: folder).map { Victim(url: $0, stamp: FileStamp(of: $0)) }
                }
                var asked: [Victim]?
                // Then there is no photo to ask about or to leave alone, and nothing can be put there yet.
                let isOnlyShown = clashes.allSatisfy(Self.isLeftover)
                let action: ConflictAnswer.Action
                if let sticky {
                    action = sticky
                } else {
                    switch policy {
                    case .always(let a):
                        action = a
                    case .ask where isOnlyShown:
                        action = .replace
                    case .ask(let resolve):
                        var withExtras = 0
                        if pendingConflicts > 0 {
                            // Read-only look-ahead for the alert, once per run.
                            if extrasAhead == nil { extrasAhead = lookAheadExtras(after: index) }
                            withExtras = (extrasAhead ?? []).filter { $0 > index }.count
                        }
                        asked = existing()
                        let answer = await resolve(FileConflict(
                            incoming: group, existing: clashes, destinationFolder: folder,
                            remainingConflicts: max(0, pendingConflicts),
                            remainingWithExtraFiles: withExtras))
                        action = answer.action
                        if answer.applyToRemaining { sticky = answer.action }
                    }
                }
                if stopRequested() { cancelled = true; break }

                switch action {
                case .skip where !isOnlyShown:
                    skipped.append(.init(group: group, reason: .conflictSkipped))
                    yield(progress(index + 1, current: group.primary.lastPathComponent, finished: false))
                    continue
                case .keepBoth:
                    let names = Self.freeNames(for: group.allURLs.map(\.lastPathComponent),
                                               stem: Self.stem(of: group), in: folder)
                    targets = names.map { folder.appendingPathComponent($0) }
                case .replace, .skip:
                    victims = asked ?? existing()
                    if let shown = isOnlyShown ? clashes.first : victims.map(\.url).first(where: Self.isLeftover) {
                        failures.append(.init(group: group, error: Self.stillShown(shown, Self.tryAgain)))
                        yield(progress(index + 1, current: group.primary.lastPathComponent, finished: false))
                        continue
                    }
                }
            }

            let staged: [StagedFile]
            do {
                staged = try stage(kind, group, to: targets, replacing: victims)
            } catch {
                failures.append(.init(group: group, error: error))
                yield(progress(index + 1, current: group.primary.lastPathComponent, finished: false))
                continue
            }
            // The two folders are one folder reached through two paths: replacing the photo would
            // delete it, and then its copy.
            if staged.contains(where: { Self.isInFolder($0, folder) }) {
                removeTemps(of: staged)
                skipped.append(.init(group: group, reason: .alreadyInFolder))
                yield(progress(index + 1, current: group.primary.lastPathComponent, finished: false))
                continue
            }
            // Between two network disks nothing proves that they are two folders: a copy first, before the turn.
            let doomed = kind == .move ? staged.filter { $0.temp != nil }.map { (file: $0.from, stays: $0.to) } : []
            let now = progress(index, current: group.primary.lastPathComponent, finished: false), size = sizes[index]
            let safety = await safetyCopies(doomed) { done, all in
                yield(now.with(bytesDone: now.bytesDone + Int64(Double(size) * done / max(all, 1))))
                return !(Task.isCancelled || stop?.isStopped == true)
            }
            guard !safety.isStopped else {
                removeTemps(of: staged)
                cancelled = true
                break
            }
            let outcome = await commit(kind, group, staged, replacing: victims, safety, lost)
            if let item = outcome.item { items.append(item) }
            if let error = outcome.error { failures.append(.init(group: group, error: error)) }
            if outcome.item != nil, outcome.error != nil { inBoth += 1 }
            notPutBack.append(contentsOf: outcome.notPutBack)
            removedByReplace.append(contentsOf: outcome.removed)
            stranded.append(contentsOf: outcome.stranded)
            leftCopies.append(contentsOf: outcome.leftCopies)
            yield(progress(index + 1, current: group.primary.lastPathComponent, finished: false))
        }
        let unproven = items.filter { !$0.safetyCopies.isEmpty }
        if !unproven.isEmpty {
            let gone = await goneFromFolders(unproven.flatMap(\.result.allURLs))
            for i in items.indices.reversed() where !gone.isDisjoint(with: items[i].result.allURLs) {
                let back = Undone()
                guard await bringBackVanished(items[i], gone, back, lost) else { continue }
                failures.append(.init(group: items[i].source, error: back.errors.first ?? Self.vanished(items[i].result.primary)))
                items.remove(at: i)
            }
        }
        let doneCount = items.count + skipped.count + failures.count - inBoth
        // A stop that lands after the last group changed nothing: not "cancelled".
        if stopRequested(), doneCount < groups.count { cancelled = true }
        yield(progress(doneCount, current: nil, finished: true))

        let kept = Set(items.flatMap(\.keptSources))
        let all = items.flatMap { item in zip(item.source.allURLs, item.result.allURLs).map { FileMove(from: $0, to: $1) } }
        let pairs = all.filter { !kept.contains($0.from) }
        switch kind {
        case .copy:
            publish(.init(kind: .copy, removed: removedByReplace, added: pairs.map(\.to) + leftCopies, moved: []))
        case .move:
            publish(.init(kind: .move, removed: removedByReplace, added: all.filter { kept.contains($0.from) }.map(\.to) + leftCopies,
                          moved: pairs + stranded))
        }
    }

    /// An existing file the user agreed to replace, as it was at that moment.
    private struct Victim {
        let url: URL
        let stamp: FileStamp?
        /// Nothing has touched it since. There is no copy yet to compare it with. Some network disks give a file
        /// another number by themselves; there the very same size and date are enough. A disk of this Mac
        /// keeps the number, so another one is another photo, whatever its size and date.
        func isTheOneAsked(onNetwork: Bool) -> Bool {
            guard let stamp, let now = FileStamp(of: url) else { return false }
            return now == stamp || (onNetwork && now.hasSizeAndDate(of: stamp))
        }
    }

    private struct Committed {
        var item: FileOpReceipt.Item?
        var error: FileOpsError?
        var notPutBack: [ReplacedFile] = []
        /// Paths of replaced files.
        var removed: [URL] = []
        var stranded: [FileMove] = []
        /// Copies of a failed photo that stay at the new place.
        var leftCopies: [URL] = []
    }

    /// The short part of a copy or move: from the backup of the old files to the last delete, under the
    /// gate. The new files are complete under their hidden names already.
    private func commit(_ kind: FileOpReceipt.Kind, _ group: ImageGroup, _ staged: [StagedFile],
                        replacing victims: [Victim], _ prepared: SafetyCopies, _ lost: LostBackups) async -> Committed {
        await FileWorkGate.shared.enter(kind == .copy ? .copy : .move, at: staged.first?.to)
        defer { FileWorkGate.shared.leave() }
        var out = Committed()
        var replaced: [ReplacedFile] = []
        let safety = await file(prepared, guarding: \.file)
        do {
            let cleared = await clearForReplace(victims, for: kind, staged, lost)
            replaced = cleared.replaced
            if let error = cleared.error { throw error }
            // Once more with the old files gone: when the two folders are one after all, the source went
            // with them, and the old file goes back.
            var staged = staged
            await announce(staged)
            if kind == .move { try checkSources(&staged) }
            let landed = try land(kind, &staged, keepingSources: !safety.isComplete), landedAt = ReadMoment.now
            try checkArrival(of: safety)
            // The new photo is there: from now on the old one is an ordinary replaced photo.
            for file in replaced { if let aside = file.chainMovedTo { await backups?.startClock(chainAt: aside) } }
            // Rated while it was being replaced: that was the old photo, and Undo gives it back so.
            for i in replaced.indices {
                replaced[i].landedAt = landedAt
                await rateTrashed(replaced[i])
                if let stars = replaced[i].stars { replaced[i].stars = await metadata?.withRatedMeanwhile(stars, at: replaced[i].original) }
            }
            for move in landed.moves {
                // A source that stayed keeps its history and rating; the new file gets the rating too.
                if kind == .copy || landed.kept.contains(move.from) { await copyMetadata(move.from, move.to) }
                else { await rekey(move.from, move.to, lost) }
            }
            // Last, because a locked file takes no stars.
            if kind == .copy { for file in staged { Self.relock(file.to, file.lock) } }
            for file in replaced { await metadata?.replaceEnded(file.original) }     // also a RAW nothing came for
            let map = Dictionary(uniqueKeysWithValues: landed.moves.map { ($0.from, $0.to) })
            var item = FileOpReceipt.Item(source: group, result: Self.mapGroup(group) { map[$0] ?? $0 }, replaced: replaced)
            // As `land` saw them. By now another program can have put another photo there. The stars and the
            // lock that came since change neither number, size nor date.
            for file in staged {
                item.stamps[file.from] = file.source
                item.stamps[file.to] = file.placed?.stamp
            }
            if kind == .copy { item.locked = staged.filter { $0.lock != 0 }.map(\.to) }
            item.keptSources = landed.kept
            item.isKeptForLackOfRoom = safety.problem == .noRoom && !landed.kept.isEmpty
            for copy in safety.copies {
                if landed.kept.contains(copy.file) { if let record = copy.record { await backups?.forget(record) } }
                else { item.safetyCopies[copy.file] = copy.record }
            }
            out.item = item
            out.removed = replaced.map(\.original)
            if !landed.kept.isEmpty { out.error = safety.whyKept(landed.kept) }
        } catch {
            // Nothing of this group landed: give the replaced files back.
            let shown = replaced.map(\.original).first(where: Self.isLeftover)
            removeTemps(of: staged)
            let back = await putBack(replaced, lost)
            await didNotArrive(staged)              // after it: what the user rated meanwhile goes to the old photo
            out.notPutBack = back.failed.map(\.file)
            out.removed = back.failed.map(\.file.original).filter { Self.isAway($0) }
            var left = back.leftovers
            var cause = Self.map(error, url: group.primary)
            let gone = await bringBack(safety)
            out.notPutBack += gone
            left.inBackups += gone.map(\.original)
            if case .notUndone(let half, let inner) = cause {
                left.notMovedBack = half.notMovedBack
                left.inBoth = half.inBoth
                cause = inner
                for file in left.notMovedBack { await rekey(file.from, file.to, lost) }
                for file in left.inBoth { await copyMetadata(file.from, file.to) }
                out.stranded = left.notMovedBack
                out.leftCopies = left.inBoth.map(\.to)
            }
            if case .nameTaken = cause, let shown {
                cause = Self.stillShown(shown, left.inBackups.isEmpty ? ", so “\(shown.lastPathComponent)” was not replaced." : Self.useKeptPhotos)
            }
            out.error = left.isEmpty ? cause : .notUndone(left, cause: cause)
        }
        await backups?.landed(safety.copies.compactMap(\.record))
        return out
    }

    /// One file of a group on its way. `temp` is its complete copy under a hidden name in the
    /// destination folder; nil for a move on one volume, which is a plain rename.
    private struct StagedFile {
        let from: URL
        let to: URL
        let temp: URL?
        /// The source as it was before its first byte was copied. Only that file may be removed: any
        /// other one there has content the copy does not have.
        var source: FileStamp?
        /// The source's lock, for the copy at its final name. The hidden file never has it.
        var lock: UInt32 = 0
        /// The file at `to` as this operation put it there. Any other file there is not ours.
        var placed: PlacedFile?

        var sourceIsAsCopied: Bool { source != nil && FileStamp(of: from) == source }
        var isStillOurs: Bool { placed != nil && PlacedFile(at: to) == placed }

        /// The source can still be taken for the file whose copy is at `copy`, its hidden or its final name:
        /// it looks as it did, or it has exactly that content. In the second case it is remembered as it looks
        /// now. `staysThere`: nothing will be deleted at the source (Copy), so the same content is enough, and
        /// nothing is written in its folder to find out.
        mutating func sourceIsCopied(at copy: URL, staysThere: Bool = false) -> Bool {
            if sourceIsAsCopied { return true }
            let now = FileStamp(of: from)            // before the comparison: a later change shows
            guard staysThere ? FileContent.isSame(from, copy) : FileContent.isSpare(from, copyOf: copy) else { return false }
            source = now
            return true
        }

        /// One of the two files may go, because the other one is there and has the same content. That one is read for it:
        /// a disk can go on showing the name, the size and the date of a file that is gone. The source goes when a
        /// piece of the new copy can be read, which was written and checked a moment ago; the new copy goes,
        /// after a failure, only when every byte is the same.
        mutating func isInBothPlaces(removing file: URL) -> Bool {
            let other = file == from ? to : from
            if file == from, sourceIsAsCopied, isStillOurs, FileOps.isProven(other) { return true }
            let now = (source: FileStamp(of: from), placed: PlacedFile(at: to))
            guard FileContent.isSpare(file, copyOf: other) else { return false }
            (source, placed) = now
            return true
        }

        /// Good enough to move or copy it back to where it came from, which deletes nothing: the same
        /// size, and the same number or date.
        var canGoBack: Bool {
            guard let placed, let now = PlacedFile(at: to) else { return false }
            return now == placed || (now.stamp.size == placed.stamp.size
                && (now.stamp.inode == placed.stamp.inode || now.stamp.hasSizeAndDate(of: placed.stamp)))
        }
    }

    /// Volume, inode, size and date.
    struct PlacedFile: Equatable {
        let device: dev_t
        let stamp: FileStamp

        init?(at url: URL) {
            var st = stat()
            guard lstat(url.path, &st) == 0, let stamp = FileStamp(of: url) else { return nil }
            device = st.st_dev
            self.stamp = stamp
        }
    }

    private func stage(_ kind: FileOpReceipt.Kind, _ group: ImageGroup, to targets: [URL],
                       replacing victims: [Victim]) throws(FileOpsError) -> [StagedFile] {
        let files = zip(group.allURLs, targets).map { FileMove(from: $0, to: $1) }.filter { Self.exists($0.from) }
        guard !files.isEmpty else { throw Self.notThere(group.primary) }
        // A link copied over the very photo it leads to: the photo would go and a link to nothing stay.
        if let link = files.first(where: { file in
            SymbolicLink.isLink(file.from) && victims.contains { Self.sameFile(SymbolicLink.realFile(of: file.from), $0.url) }
        }) {
            throw .io(link.from, reason: "It is a link to the photo it would replace.")
        }
        for victim in victims { try Self.checkCanChange(victim.url) }
        // A new name must be one that Shrike can undo, delete and change afterwards.
        for file in files {
            if kind == .move { try Self.checkCanChange(file.from) }         // first: the photo's own name is the reason
            try Self.checkCanChange(file.to)
        }
        return try stage(kind, files, replacing: !victims.isEmpty)
    }

    /// Step 1: writes every file of a group completely under a hidden name in the destination. Nothing
    /// else is touched, so a failure (the usual one: a full or disconnected disk) only removes the
    /// hidden files. `replacing`: old files are deleted next, so what was written is also flushed to
    /// the disk; many network and USB disks report a failed write only then.
    private func stage(
        _ kind: FileOpReceipt.Kind, _ pairs: [FileMove], replacing: Bool
    ) throws(FileOpsError) -> [StagedFile] {
        if kind == .move {
            for pair in pairs {
                try Self.checkCanChange(pair.from)
                if sameVolume(pair.from, pair.to.deletingLastPathComponent()) { try Self.checkCanChange(pair.to) }
            }
        }
        if let first = pairs.first { TemporaryFileSweeper.sweep(in: first.to.deletingLastPathComponent()) }
        var staged: [StagedFile] = []
        for pair in pairs {
            guard kind == .copy || !sameVolume(pair.from, pair.to.deletingLastPathComponent()) else {
                staged.append(StagedFile(from: pair.from, to: pair.to, temp: nil))
                continue
            }
            let temp = Self.transferTempURL(for: pair.to)
            var file = StagedFile(from: pair.from, to: pair.to, temp: temp, source: FileStamp(of: pair.from),
                                  lock: Self.lock(of: pair.from))
            staged.append(file)
            do {
                suppress([temp])
                try copyFile(pair.from, temp)
                Self.unlock(own: temp)
                try Self.checkComplete(temp, copyOf: pair.from)
                // Saved while it was read: the copy can be half old, half new.
                guard file.sourceIsCopied(at: temp, staysThere: kind == .copy) else { throw Self.changedMeanwhile(pair.from) }
                staged[staged.count - 1] = file
                if replacing { try Self.flush(temp) }
            } catch {
                removeTemps(of: staged)
                throw Self.map(error, from: pair.from, to: pair.to)
            }
        }
        return staged
    }

    private static func changedMeanwhile(_ url: URL) -> FileOpsError {
        exists(url) ? .io(url, reason: "The photo was changed at the same moment.") : notThere(url)
    }

    /// Before anything is removed for a move: every source is still the file that was copied.
    private func checkSources(_ staged: inout [StagedFile]) throws {
        for i in staged.indices {
            let isThere = if let temp = staged[i].temp { staged[i].sourceIsCopied(at: temp) } else { Self.exists(staged[i].from) && !Self.isAway(staged[i].from) }
            guard isThere else { throw Self.changedMeanwhile(staged[i].from) }
        }
    }

    /// The source folder of `file` is `folder`, whatever the paths say. On one volume the folder's own
    /// identity tells. Through two mounts of one network disk it does not; there the hidden copy, whose
    /// name exists nowhere else, shows up next to the source.
    private static func isInFolder(_ file: StagedFile, _ folder: URL) -> Bool {
        let parent = file.from.deletingLastPathComponent()
        var a = stat(), b = stat()
        if stat(parent.path, &a) == 0, stat(folder.path, &b) == 0, a.st_dev == b.st_dev, a.st_ino == b.st_ino { return true }
        guard let temp = file.temp else { return false }
        return exists(parent.appendingPathComponent(temp.lastPathComponent))
    }

    // MARK: Two network disks

    /// `a` and `b` are on two different network disks. Those can be two shares of ONE folder, and a server
    /// that shows new names late makes every check of `isInFolder` and `FileContent.isSpare` say "two folders".
    /// Then a file and its copy are the same file, and deleting the one deletes both. Nothing on this side can
    /// tell, so before a delete that counts on the other file there is a safety copy.
    private func isUnproven(_ a: URL, _ b: URL) -> Bool {
        isOnNetwork(a.deletingLastPathComponent()) && isOnNetwork(b.deletingLastPathComponent()) && !sameVolume(a, b.deletingLastPathComponent())
    }

    /// A file that is about to be deleted because `stays` is there.
    private struct SafetyCopy {
        let file: URL
        let stays: URL
        var ready: BackupStore.PreparedBackup?
        var record: BackupRecord?
    }

    private struct SafetyCopies {
        var copies: [SafetyCopy] = []
        /// Why a file that needs a copy has none.
        enum Problem { case noRoom, failed, changed }
        var problem: Problem?
        /// Without it nothing may be deleted.
        var isComplete: Bool { problem == nil }
        var isStopped = false

        /// The error for the files that were not deleted.
        func whyKept(_ kept: [URL]) -> FileOpsError {
            switch problem {
            case nil, .changed?: .changedDuringMove(kept)
            case .noRoom?: .keptWithoutSafetyCopy(kept, noRoom: true)
            case .failed?: .keptWithoutSafetyCopy(kept, noRoom: false)
            }
        }
    }

    private static func problem(_ error: any Error) -> SafetyCopies.Problem {
        if case .insufficientSpace? = error as? BackupError { .noRoom } else { .failed }
    }

    /// Copies and compares each file that needs it. The long part, before the gate. `heard`: bytes done, of all; false stops.
    private func safetyCopies(_ files: [(file: URL, stays: URL)], heard: (@Sendable (Double, Double) -> Bool)? = nil) async -> SafetyCopies {
        var out = SafetyCopies()
        let files = files.filter { isUnproven($0.file, $0.stays) }
        guard !files.isEmpty else { return out }
        let size = files.reduce(Int64(0)) { $0 + Self.fileSize($1.file) }, all = 2 * Double(size)
        guard let backups, backups.hasRoom(for: size) else {
            out.problem = backups == nil ? .failed : .noRoom
            return out
        }
        var before = 0.0
        let told = OSAllocatedUnfairLock(initialState: -1.0)
        for (file, stays) in files {
            do {
                let start = before
                let ready = try await backups.prepareBackup(file, isSafetyCopy: true) { done in
                    let now = start + Double(done)
                    guard let heard, told.withLock({ last in                  // a hundred steps are enough
                        guard now - last > all / 100 || now == all else { return false }
                        last = now
                        return true
                    }) else { return true }
                    return heard(now, all)
                }
                before += 2 * Double(Self.fileSize(file))
                out.copies.append(SafetyCopy(file: file, stays: stays, ready: ready))
            } catch {
                for copy in out.copies { if let ready = copy.ready { backups.discard(ready) } }
                out.copies = []
                out.problem = Self.problem(error)
                out.isStopped = error is CancellationError
                break
            }
        }
        return out
    }

    /// Under the gate: gives the copies their records. All of them, or none and `isComplete` is false.
    /// `place`: where the photo's history is until the operation reports it elsewhere.
    private func file(_ prepared: SafetyCopies, guarding place: KeyPath<SafetyCopy, URL>) async -> SafetyCopies {
        var out = prepared
        let photo = UUID()
        for i in out.copies.indices {
            guard let ready = out.copies[i].ready, let backups else { continue }
            out.copies[i].ready = nil
            guard out.isComplete else { backups.discard(ready); continue }
            do {
                out.copies[i].record = try await backups.keepAside(ready, photo: photo, stays: out.copies[i].stays, guarding: out.copies[i][keyPath: place])
                if out.copies[i].record == nil { out.problem = .changed }
            } catch { out.problem = Self.problem(error) }
        }
        guard !out.isComplete else { return out }
        for copy in out.copies { if let record = copy.record { await backups?.forget(record) } }
        out.copies = []
        return out
    }

    /// After the deletes: what was to stay is there. What the system knows at once; `goneFromFolders` asks later.
    private func checkArrival(of safety: SafetyCopies) throws {
        for copy in safety.copies where Self.isAway(copy.file) && Self.isGone(copy.stays) {
            throw Self.vanished(copy.stays)
        }
    }

    private static func vanished(_ url: URL) -> FileOpsError {
        .io(url, reason: "It was not at the new place afterwards, so it was put back.")
    }

    /// Only "no such file" counts. Never open it for writing to be surer: on some servers that makes an empty file.
    private static func isGone(_ url: URL) -> Bool {
        let fd = open(url.path, O_RDONLY)
        guard fd >= 0 else { return errno == ENOENT }
        close(fd)
        return false
    }

    /// Which of the files are gone from their folders. For a while the system's cache answers `stat` and `open` for a
    /// file that is no longer on the server; the folder's listing is asked anew, and reading it changes nothing.
    /// One listing for each folder, after the whole operation and outside the gate. A name that is missing is
    /// looked for a second time a little later: a wrong yes would put a photo in both folders.
    private func goneFromFolders(_ files: some Collection<URL>) async -> Set<URL> {
        func missing(_ files: [URL]) -> [URL] {
            Dictionary(grouping: files) { $0.deletingLastPathComponent() }.flatMap { folder, files -> [URL] in
                guard let names = try? FileManager.default.contentsOfDirectory(atPath: folder.path) else { return [] }     // not known
                let there = Set(names.map(CanonicalPath.fold))
                return files.filter { !there.contains(CanonicalPath.fold($0.lastPathComponent)) }
            }
        }
        let first = missing(Array(files))
        guard !first.isEmpty else { return [] }
        let delay = arrivalDelay
        await Task.detached { try? await Task.sleep(for: delay) }.value           // also after a cancel
        return Set(missing(first))
    }

    /// After a failure: a file that is gone comes back from its safety copy, to its own place or (`toOther`) to
    /// the place of the one that should have stayed. Returns what could not come back; that is held. The
    /// copies stay for their day in any case: once something was deleted, what the system shows is no proof
    /// that a photo is there.
    private func bringBack(_ safety: SafetyCopies, toOther: Bool = false) async -> [ReplacedFile] {
        var failed: [ReplacedFile] = []
        let photo = UUID()
        for copy in safety.copies {
            guard let record = copy.record, let backups else { continue }
            let place = toOther ? copy.stays : copy.file
            if Self.exists(place) ? FileContent.isSame(place, record.backupURL) : writeBack(record, to: place) { continue }
            // One folder after all, and the photo is there again through the other path (a Replace put it back).
            let other = toOther ? copy.file : copy.stays
            if FileContent.isSame(other, record.backupURL), await goneFromFolders([other]).isEmpty { continue }
            let named = record.with(originalPath: CanonicalPath.of(place))
            _ = await backups.keepUntilRestored(named, photo: photo, stars: await metadata?.records(for: [place])[place])
            failed.append(ReplacedFile(original: place, trashed: nil, backup: named))
        }
        return failed
    }

    /// The later look for an Undo. `file` and `stays` as in `SafetyCopy`; what is gone comes back to `stays`.
    private func lookAgain(_ copies: [SafetyCopy], _ done: Undone) async {
        let missing = await goneFromFolders(copies.map(\.stays)), gone = copies.filter { missing.contains($0.stays) }
        guard !gone.isEmpty else { return }
        await FileWorkGate.shared.enter(.undo, at: gone.first?.stays)
        defer { FileWorkGate.shared.leave() }
        let failed = await bringBack(SafetyCopies(copies: gone), toOther: true).map(\.original)
        guard !failed.isEmpty else { return }
        var left = TransferLeftovers()
        left.inBackups = failed
        done.errors.append(.notUndone(left, cause: .notFound(failed[0])))
    }

    /// Only the bytes, compared: the photo's stars and history are at the path still.
    private func writeBack(_ record: BackupRecord, to place: URL) -> Bool {
        guard let staged = try? stage(.copy, [FileMove(from: record.backupURL, to: place)], replacing: true) else { return false }
        defer { removeTemps(of: staged) }
        guard let temp = staged.first?.temp, FileContent.isSame(temp, record.backupURL) else { return false }
        return (try? Self.renameExclusive(from: temp, to: place)) != nil
    }

    /// Undo of a move whose photo is at neither place: it comes back from the safety copies. False when there is
    /// nothing to do here.
    private func bringBackVanished(_ item: FileOpReceipt.Item, _ gone: Set<URL>, _ done: Undone, _ lost: LostBackups) async -> Bool {
        let files = zip(item.source.allURLs, item.result.allURLs).filter { item.safetyCopies[$0.0] != nil }
        guard !files.isEmpty, files.allSatisfy({ Self.isAway($0.0) && gone.contains($0.1) }),
              await backups?.has(files.compactMap { item.safetyCopies[$0.0] }) == true else { return false }
        await FileWorkGate.shared.enter(.undo, at: item.source.primary)
        defer { FileWorkGate.shared.leave() }
        let photo = UUID()
        var left = TransferLeftovers()
        for (source, result) in files {
            guard let record = item.safetyCopies[source] else { continue }
            await rekey(result, source, lost)
            guard writeBack(record, to: source) else {
                _ = await backups?.keepUntilRestored(record, photo: photo, stars: await metadata?.records(for: [source])[source])
                left.inBackups.append(source)
                continue
            }
            done.moved.append(FileMove(from: result, to: source))
        }
        await putOldBack(item, left.isEmpty ? nil : .notUndone(left, cause: .notFound(item.result.primary)), done, lost)
        return true
    }

    /// The end of the safety copies: a day after the move Shrike looks for each photo. It is at its place (or
    /// Shrike took it away itself, see `BackupStore.rekey`): the copy goes. The disk is not connected: it waits, a month at most.
    /// Not there: it is held, and the next launch notice asks the user (`BackupStore.heldPhotos`). A photo that the user
    /// deleted in the Finder is asked about too; Shrike can't tell the two apart.
    ///
    /// The photo is read for it completely, once, so the round of every day does this, which begins after the launch
    /// (`BackupCleanUp`). It is outside the gate and outside this actor: a slow server can take its time. What was
    /// compared is settled at once, so a round that is cut off goes on where it was.
    public func settleSafetyCopies() async { await settleSafetyCopies(comparing: { !Task.isCancelled }) }

    /// `goOn`: false stops the reading, which then decides nothing. nil: whatever needs it waits for the next round. The
    /// launch and a Move between two network disks don't hold up the user for it.
    func settleSafetyCopies(comparing goOn: (@Sendable () -> Bool)?) async {
        guard let backups else { return }
        var missing: [BackupStore.DueCopy] = [], away: [BackupStore.DueCopy] = []
        let due = await backups.dueSafetyCopies()
        // The system can show a file that is gone, and say "no such file" for one that is there: the listings decide.
        func unlisted(_ urls: [URL]) async -> Set<URL> {
            await goneFromFolders(Set(urls).filter { Self.isDirectory($0.deletingLastPathComponent()) })
        }
        var gone = await unlisted(due.map(\.place))
        gone.formUnion(await unlisted(due.filter { gone.contains($0.place) || !Self.exists($0.place) }.flatMap(\.others)))
        for copy in due {
            // The held ones are few, and the notice at launch must not ask about a photo that is there.
            var goOn = goOn
            if goOn == nil, copy.isHeld { goOn = { !Task.isCancelled } }
            switch await look(for: copy, gone, comparing: goOn) {
            case .there(let url, let stamp):
                await FileWorkGate.shared.enter(.backups)
                // Once more, right before the copy goes. Changed, or not to be read: nothing is decided now.
                if stamp != nil, FileStamp(of: url) == stamp, Self.isProven(url) { await backups.settle(copy) }
                FileWorkGate.shared.leave()
            case .missing: if !copy.isHeld { missing.append(copy) }
            case .unknown: if copy.isOverdue, !copy.isHeld { away.append(copy) }
            case .notRead: break
            }
        }
        guard !missing.isEmpty || !away.isEmpty else { return }
        await FileWorkGate.shared.enter(.backups)
        defer { FileWorkGate.shared.leave() }
        let awayIDs = Set(away.map(\.record.id))
        for copy in missing + away {
            // Back to where it was going; when that folder is gone (not only its disk away), to where it came from.
            let folders = awayIDs.contains(copy.record.id) ? [] : [copy.place] + copy.others.reversed()
            let path = folders.first { Self.isDirectory($0.deletingLastPathComponent()) } ?? copy.place
            await backups.settle(copy, holdAt: path, stars: await metadata?.records(for: [copy.place])[copy.place])
        }
    }

    /// `there`: the photo, and how it looked before it was compared. `notRead`: a file that has to be compared is there,
    /// and was not, or not to its end.
    private enum Look { case there(URL, FileStamp?), missing, unknown, notRead }

    /// Not on this actor.
    private nonisolated static func isSame(_ a: URL, _ b: URL, isCut: Bool = false, _ goOn: @escaping @Sendable () -> Bool) async -> Bool {
        FileContent.isSame(a, b, isCut: isCut) { _ in goOn() }
    }

    /// `gone`: what is not in the listing of its folder.
    private func look(for copy: BackupStore.DueCopy, _ gone: Set<URL>, comparing goOn: (@Sendable () -> Bool)?) async -> Look {
        let isListed = !gone.contains(copy.place), stamp = FileStamp(of: copy.place), backup = copy.record.backupURL
        var hasOtherBytes = false
        if !copy.isHeld {
            // The copy goes when the photo is there, so the photo has to be read. Listed, and not to be read: wait.
            if isListed, Self.exists(copy.place), !Self.isProven(copy.place) { return .unknown }
            if let history = copy.history, isListed, stamp != nil {
                guard let goOn, goOn() else { return .notRead }
                if await Self.isSame(history.backupURL, backup, goOn) { return .there(copy.place, stamp) }
                if !goOn() { return .notRead }
                hasOtherBytes = true                    // it was broken already when Shrike saved it
            }
        }
        // Every byte: a file of the right size can be another photo, or a broken one.
        for url in [copy.place] + copy.others where !gone.contains(url) && BackupStore.writeStamp(of: url)?.size == copy.record.byteSize {
            guard let goOn, goOn() else { return .notRead }
            let stamp = FileStamp(of: url)
            if await Self.isSame(url, backup, goOn) { return .there(url, stamp) }
            if !goOn() { return .notRead }
            if url == copy.place { hasOtherBytes = true }
        }
        if copy.isHeld { return .missing }
        if isListed, Self.exists(copy.place) {
            guard Self.isProven(copy.place) else { return .unknown }        // it stopped answering while it was read
            // Of another length, and the same as far as the shorter one goes: cut off, or filled up. An edited photo
            // differs at once, so this reads little of it.
            if let size = stamp?.size, let whole = copy.record.byteSize, size != whole, !SymbolicLink.isLink(copy.place) {
                guard let goOn, goOn() else { return .notRead }
                let isShorter = size < whole
                if await Self.isSame(isShorter ? copy.place : backup, isShorter ? backup : copy.place, isCut: true, goOn) { return .missing }
                if !goOn() { return .notRead }
            }
            return SymbolicLink.isLink(copy.place) || BackupStore.wasEdited(backup, to: copy.place, ofOneSize: hasOtherBytes) ? .there(copy.place, stamp) : .missing
        }
        // Not connected: the folder is missing, or an empty one of this Mac is where the disk would be.
        var folder = copy.place.deletingLastPathComponent()
        guard Self.missingDisk(of: folder) == nil else { return .unknown }
        if Self.isDirectory(folder) { return gone.contains(copy.place) && isOnNetwork(folder) ? .missing : .unknown }
        var st = stat()
        guard lstat(folder.path, &st) != 0, [ENOENT, ENOTDIR].contains(errno) else { return .unknown }
        while !Self.isDirectory(folder), folder.path != "/" { folder.deleteLastPathComponent() }
        return isOnNetwork(folder) ? .missing : .unknown
    }

    private func removeTemps(of staged: [StagedFile]) {
        for file in staged { if let temp = file.temp { Self.removeOwn(temp) } }
    }

    /// What `land` did. `kept`: sources of a move that were not removed.
    private struct Landed {
        var moves: [FileMove]
        var kept: [URL] = []
    }

    /// Step 2: gives every staged file its final name, never over an existing file. Step 3, only when the
    /// whole group is there: deletes the sources of a move across volumes. All or nothing: on failure the
    /// files this call placed are taken back, and a file found at a final name is not touched. A source
    /// that changed after its copy is not removed, nor any after it: `kept`.
    private func land(_ kind: FileOpReceipt.Kind, _ staged: inout [StagedFile], keepingSources: Bool = false) throws(FileOpsError) -> Landed {
        var landed = Landed(moves: staged.map { FileMove(from: $0.from, to: $0.to) })
        var current = staged[0]
        do {
            for (i, file) in staged.enumerated() {
                current = file
                FileWorkGate.shared.nowAt(file.to)
                suppress([file.from, file.to] + (file.temp.map { [$0] } ?? []))
                try checkpoint?(.place, file.to)
                if let temp = file.temp {
                    try Self.renameExclusive(from: temp, to: file.to)
                } else {
                    try FileManager.default.moveItem(at: file.from, to: file.to)
                }
                staged[i].placed = PlacedFile(at: file.to)     // after the rename: FAT numbers files by place
            }
            if kind == .move, keepingSources {
                landed.kept = staged.map(\.from).filter { !Self.isAway($0) }
            } else if kind == .move {
                // All of them before the first one goes, so a changed file keeps its whole photo here ...
                for i in staged.indices where staged[i].temp != nil && !Self.isAway(staged[i].from) {
                    guard staged[i].isInBothPlaces(removing: staged[i].from) else {
                        landed.kept = staged.map(\.from).filter { !Self.isAway($0) }
                        return landed
                    }
                }
                // ... and each one right before its own delete.
                for (i, file) in staged.enumerated() where file.temp != nil {
                    current = file
                    FileWorkGate.shared.nowAt(file.from)
                    suppress([file.from])
                    try checkpoint?(.removeSource, file.from)
                    guard !Self.isAway(file.from) else { continue }     // its disk was pulled: nothing to remove
                    guard staged[i].isInBothPlaces(removing: file.from) else {
                        landed.kept = staged[i...].map(\.from).filter { !Self.isAway($0) }
                        break
                    }
                    do { try removeFile(file.from) } catch {
                        // On a network disk the unlink can succeed and still report an error, and a
                        // disk that was pulled has no source any more. Only when the source is really
                        // still there is the move undone; otherwise the new copy is the only one we can
                        // see and it stays.
                        if !Self.isAway(file.from) { throw error }
                    }
                }
            }
        } catch {
            var left = TransferLeftovers()
            (left.notMovedBack, left.inBoth) = takeBack(kind, staged.filter { $0.placed != nil })
            removeTemps(of: staged)
            let cause = Self.map(error, from: current.from, to: current.to)
            throw left.isEmpty ? cause : .notUndone(left, cause: cause)
        }
        return landed
    }

    /// Reverses `land` for the files it placed. A file at the new place is removed only while its source has the
    /// same content: a source that merely exists can be another version, or this very file seen through another
    /// path. Returns what stays at the new place: the files that are only there, and those that are in both
    /// places. After a move across volumes that can't be reversed the new place keeps every file that
    /// landed, so a RAW + JPEG pair stays together there.
    private func takeBack(_ kind: FileOpReceipt.Kind, _ placedFiles: [StagedFile]) -> (onlyThere: [FileMove], both: [FileMove]) {
        let fm = FileManager.default
        var placed = placedFiles
        func move(_ file: StagedFile) -> FileMove { FileMove(from: file.from, to: file.to) }
        var onlyThere: [FileMove] = []
        for (i, file) in placed.enumerated() where kind == .move && Self.isAway(file.from) {
            suppress([file.from, file.to])
            do {
                guard file.canGoBack else { throw FileOpsError.notFound(file.from) }
                if file.temp == nil {
                    try fm.moveItem(at: file.to, to: file.from)
                } else {
                    let back = try stage(.copy, [FileMove(from: file.to, to: file.from)], replacing: false)
                    defer { removeTemps(of: back) }                       // gone already when the rename worked
                    if let temp = back.first?.temp { try Self.renameExclusive(from: temp, to: file.from) }
                    placed[i].source = FileStamp(of: file.from)
                }
            } catch {
                if Self.exists(file.to) { onlyThere.append(move(file)) }
            }
        }
        var both: [FileMove] = []
        for i in placed.indices where placed[i].temp != nil && !Self.isAway(placed[i].from) && Self.exists(placed[i].to) {
            let file = placed[i]
            suppress([file.to])
            // Between two network disks the copy can be the photo itself: it stays, and is named.
            if onlyThere.isEmpty, !isUnproven(file.to, file.from), placed[i].isInBothPlaces(removing: file.to) {
                do { try fm.removeItem(at: file.to); continue } catch {}
            }
            // Another app's file at the name is not a copy of ours and nothing to report.
            if file.isStillOurs || file.canGoBack || FileStamp(of: file.to)?.size == file.placed?.stamp.size { both.append(move(file)) }
        }
        return (onlyThere, both)
    }

    /// The copy has as many bytes as its source. The last check before an old photo may be deleted.
    ///
    /// Only the size, and the system's own errors while it copied, unlike a backup, which is compared byte by
    /// byte. The reason is time: this is every file of a Move, often thousands across two disks, and all of them
    /// would be read twice. A backup is one file, and nothing else is left when it is wrong.
    private static func checkComplete(_ copy: URL, copyOf source: URL) throws {
        var a = stat(), b = stat()
        guard lstat(source.path, &a) == 0, lstat(copy.path, &b) == 0, a.st_size == b.st_size else {
            throw FileOpsError.io(source, reason: "The copy is not complete.")
        }
    }

    /// Waits until the file is written to the disk. A volume that can't do this is not an error.
    static func flush(_ url: URL) throws {
        var st = stat()
        guard lstat(url.path, &st) == 0, st.st_mode & S_IFMT == S_IFREG else { return }
        let fd = open(url.path, O_RDONLY)
        guard fd >= 0 else { return }
        defer { close(fd) }
        guard fsync(fd) != 0 else { return }
        let code = errno
        if code == EINVAL || code == ENOTSUP { return }
        throw NSError(domain: NSPOSIXErrorDomain, code: Int(code))
    }

    /// Replace: moves the old files to the Trash. On a volume without a Trash a file is deleted, but
    /// only when a verified backup exists that is safe from every clean-up. Every file has its backup
    /// before the first one goes, and only the files the user agreed to replace go: one that changed since
    /// (another app saved it, another window put its photo there) stops the Replace. On an error
    /// `replaced` lists what is gone already; the caller puts it back.
    private func clearForReplace(
        _ victims: [Victim], for kind: FileOpReceipt.Kind, _ staged: [StagedFile], _ lost: LostBackups
    ) async -> (replaced: [ReplacedFile], error: FileOpsError?) {
        func changed(_ url: URL) -> FileOpsError {
            .io(url, reason: "The photo to replace changed at the same time.")
        }
        let photo = UUID()          // the old files of one Replace are one photo
        var done: [ReplacedFile] = []
        var current = victims.first?.url
        do {
            var staged = staged
            if kind == .move { try checkSources(&staged) }
            var copies: [(victim: Victim, stamp: FileStamp?, record: BackupRecord?)] = []
            /// It looks as it did at its backup, or its backup has exactly its content.
            func mayGo(_ url: URL, _ stamp: FileStamp?, _ record: BackupRecord?) -> Bool {
                (stamp != nil && FileStamp(of: url) == stamp) || record.map { FileContent.isSpare(url, copyOf: $0.backupURL) } == true
            }
            for victim in victims where Self.exists(victim.url) {     // gone meanwhile: nothing to replace
                current = victim.url
                FileWorkGate.shared.nowAt(victim.url)
                guard victim.isTheOneAsked(onNetwork: isOnNetwork(victim.url)) else { throw changed(victim.url) }
                let stamp = FileStamp(of: victim.url)
                var record: BackupRecord?
                if let backups, !SymbolicLink.isLink(victim.url) {
                    do {
                        record = try await backups.backup(victim.url, reason: Self.replaceBackupReason)
                    } catch {
                        throw FileOpsError.backupFailed(victim.url, reason: "\(error)")
                    }
                }
                copies.append((victim, stamp, record))
            }
            if kind == .move { try checkSources(&staged) }          // the backups can take a while
            for (victim, stamp, record) in copies {
                let url = victim.url
                current = url
                FileWorkGate.shared.nowAt(url)
                suppress([url])
                try checkpoint?(.removeOld, url)
                guard Self.exists(url) else {
                    guard Self.isDirectory(url.deletingLastPathComponent()) else { throw FileOpsError.notFound(url) }
                    continue
                }
                guard mayGo(url, stamp, record) else { throw changed(url) }
                do {
                    let trashed = try trashItem(url)
                    await rekey(url, trashed, lost)
                    await metadata?.noteRatings(at: url)
                    done.append(ReplacedFile(original: url, trashed: trashed, backup: record, stamp: stamp))
                } catch {
                    let mapped = Self.map(error, url: url, trashing: true)
                    guard case .noTrash = mapped else { throw mapped }
                    let linkTarget = try? FileManager.default.destinationOfSymbolicLink(atPath: url.path)
                    guard linkTarget != nil || (record != nil && backups != nil) else { throw mapped }
                    // The rating store notes the old photo while it is still there, so its stars go neither
                    // to the new photo nor away. Awaited here, before the last look at the file.
                    let stars = await metadata?.records(for: [url])[url]
                    try? await metadata?.willReplace(url)
                    if let linkTarget {
                        guard mayGo(url, stamp, nil) else {
                            await starsBack(stars, at: url)
                            throw changed(url)
                        }
                        do { try FileManager.default.removeItem(at: url) } catch {
                            await starsBack(stars, at: url)
                            throw error
                        }
                        done.append(ReplacedFile(original: url, trashed: nil, backup: nil, linkTarget: linkTarget, stars: stars))
                        continue
                    }
                    guard let record, let backups else { throw mapped }
                    // No Trash will hold the old photo: its backup chain must follow the old photo, not
                    // the path. Otherwise "Revert to Original" on the new file at this path would bring
                    // the replaced photo back (same as `ImageExporter` step 5b). Put aside and held
                    // BEFORE the file goes, so from here on, whatever happens, the copy is kept.
                    let aside = await backups.detachForReplace(chainAt: url, untilRestored: true, photo: photo, stars: stars)
                    func chainBack() async {
                        if await backups.rekey(from: aside.aside, to: url) > 0 { lost.photos += 1 }
                        await starsBack(stars, at: url)
                    }
                    guard aside.failed == 0 else {          // not on the disk: after a restart it would expire
                        await chainBack()
                        throw FileOpsError.backupFailed(url, reason: "recordWriteFailed")
                    }
                    // Nothing is awaited from this look at the file to its delete.
                    guard mayGo(url, stamp, record) else {
                        await chainBack()
                        throw changed(url)
                    }
                    do { try FileManager.default.removeItem(at: url) } catch {
                        // When it is not sure that the photo is still there, it stays held: the backup may be the only copy.
                        if Self.isProven(url) {
                            await chainBack()
                            throw Self.map(error, url: url)
                        }
                    }
                    done.append(ReplacedFile(original: url, trashed: nil, backup: record, chainMovedTo: aside.aside,
                                             stamp: stamp, stars: stars))
                }
            }
        } catch {
            let url = current ?? URL(fileURLWithPath: "/")
            return (done, Self.map(error, from: url, to: url))
        }
        return (done, nil)
    }

    /// What `putBack` did.
    private struct PutBack {
        var restored: [URL] = []
        var failed: [(file: ReplacedFile, error: FileOpsError)] = []

        var leftovers: TransferLeftovers {
            var out = TransferLeftovers()
            for (file, _) in failed {
                if let trashed = file.trashed, FileOps.exists(trashed) {
                    out.inTrash.append(file.original)
                } else if let record = file.backup, FileOps.exists(record.backupURL) {
                    out.inBackups.append(file.original)
                } else {
                    out.withoutCopy.append(file.original)
                }
            }
            return out
        }

        /// For Undo, where the put-back itself is what failed.
        var undoError: FileOpsError? {
            guard let first = failed.first else { return nil }
            if case .notFound = first.error, failed.count == 1 { return first.error }   // "no longer in the Trash"
            return .notUndone(leftovers, cause: first.error)
        }
    }

    /// Puts Replace victims back (from the Trash, else from BackupStore), each on its own: one that
    /// fails does not stop the others. The backup of a file that could not be put back is kept until it
    /// is restored, and its chain stays away from the path, so a new photo there never inherits it.
    private func putBack(_ replaced: [ReplacedFile], _ lost: LostBackups) async -> PutBack {
        var result = PutBack()
        let photo = UUID()
        for file in replaced.reversed() {
            do {
                try await putBack(file, lost)
                result.restored.append(file.original)
            } catch {
                result.failed.append((file, Self.map(error, url: file.original)))
                await metadata?.replaceEnded(file.original)
                if let record = file.backup, let backups {
                    var stars = file.stars
                    if stars == nil, let trashed = file.trashed { stars = await metadata?.records(for: [trashed])[trashed] }  // filed there
                    lost.photos += await backups.keepUntilRestored(record, photo: photo, stars: stars)
                }
            }
        }
        return result
    }

    private func putBack(_ file: ReplacedFile, _ lost: LostBackups) async throws {
        FileWorkGate.shared.nowAt(file.original)
        await rateTrashed(file)
        /// A disk that was away when the old photo was deleted can come back with the photo on it.
        func isBack() async -> Bool {
            guard let aside = file.chainMovedTo, let record = file.backup, let backups,
                  FileContent.isSame(record.backupURL, file.original) else { return false }
            if await backups.rekey(from: aside, to: file.original) > 0 { lost.photos += 1 }
            await starsBack(file.stars, at: file.original)
            return true
        }
        if Self.exists(file.original) {
            guard await isBack() else {
                throw Self.isLeftover(file.original) ? Self.stillShown(file.original, Self.useKeptPhotos) : .nameTaken(file.original)
            }
            return
        }
        suppress([file.original])
        try checkpoint?(.putBack, file.original)
        if let trashed = file.trashed, Self.exists(trashed) {
            do {
                try FileManager.default.moveItem(at: trashed, to: file.original)
                await rekey(trashed, file.original, lost)
                return
            } catch {
                if file.backup == nil { throw error }
            }
        }
        if let target = file.linkTarget {
            try FileManager.default.createSymbolicLink(atPath: file.original.path, withDestinationPath: target)
            await starsBack(file.stars, at: file.original)
            return
        }
        guard let record = file.backup, let backups else {
            throw FileOpsError.notFound(file.trashed ?? file.original)
        }
        // Bytes first; the chain that was put aside goes back to the path only after them.
        do {
            if try await backups.restoreUnderGate(record).notSaved > 0 { lost.photos += 1 }
        } catch {
            if await isBack() { return }            // it showed up while it was being written
            throw Self.restoreError(error, record, file.original)
        }
        if let trashed = file.trashed, await backups.rekey(from: trashed, to: file.original) > 0 { lost.photos += 1 }
        await starsBack(file.stars, at: file.original)
    }

    /// A failed restore in words for the user.
    static func restoreError(_ error: any Error, _ record: BackupRecord, _ target: URL) -> FileOpsError {
        switch error as? BackupError {
        case .insufficientSpace: return .diskFull(target)
        case .backupMissing: return .notFound(record.backupURL)
        default:
            log.error("restore: \(error.localizedDescription, privacy: .public) \(String(describing: error), privacy: .private)")
            return .io(target, reason: "The old photo could not be written.")
        }
    }

    /// Undo of a move: every file of `item.result` goes back to the source
    /// folder (" 2" suffix for the group if a name was taken meanwhile). The long part, for `land`.
    private func stageBack(_ item: FileOpReceipt.Item) throws(FileOpsError) -> [StagedFile] {
        let sourceFolder = item.source.primary.deletingLastPathComponent()
        guard Self.isDirectory(sourceFolder) else { throw Self.unavailable(sourceFolder) }
        let present = zip(item.result.allURLs, item.source.allURLs).filter { !Self.isAway($0.0) }
        guard !present.isEmpty else { throw .notFound(item.result.primary) }
        let names = Self.freeNames(for: present.map(\.1.lastPathComponent),
                                   stem: Self.stem(of: item.source), in: sourceFolder)
        let pairs = zip(present, names).map {
            FileMove(from: $0.0, to: sourceFolder.appendingPathComponent($1))
        }
        return try stage(.move, pairs, replacing: false)
    }

    /// `.name.shriketransfer.<uuid>` next to the final name. The extension is the UUID, so no
    /// folder scan or viewer takes it for a photo.
    static func transferTempURL(for target: URL) -> URL {
        target.deletingLastPathComponent().appendingPathComponent(
            TemporaryFileSweeper.hiddenTempName(for: target.lastPathComponent, marker: "shriketransfer"))
    }

    /// Renames `from` to `to` and fails with EEXIST when `to` exists, in ONE system call
    /// (`renamex_np` with `RENAME_EXCL`), so a file that appears in between is never overwritten.
    /// Where the volume has no such call, falls back to check-then-rename.
    static func renameExclusive(
        from: URL, to: URL,
        syscall: (String, String) -> Int32 = { renamex_np($0, $1, UInt32(RENAME_EXCL)) },
        betweenCheckAndMove: () -> Void = {}
    ) throws {
        if syscall(from.path, to.path) == 0 { return }
        let code = errno
        if code == ENOTSUP || code == EINVAL {
            if exists(to) { throw NSError(domain: NSPOSIXErrorDomain, code: Int(EEXIST)) }
            betweenCheckAndMove()
            try FileManager.default.moveItem(at: from, to: to)
            return
        }
        throw NSError(domain: NSPOSIXErrorDomain, code: Int(code),
                      userInfo: [NSLocalizedDescriptionKey: String(cString: strerror(code))])
    }

    /// True when `file` and `folder` are on one volume (unknown counts as "different").
    @Sendable static func onSameVolume(_ file: URL, _ folder: URL) -> Bool {
        let a = try? file.resourceValues(forKeys: [.volumeIdentifierKey]).volumeIdentifier
        let b = try? folder.resourceValues(forKeys: [.volumeIdentifierKey]).volumeIdentifier
        guard let a, let b else { return false }
        return a.isEqual(b)
    }

    /// Not on a disk of this Mac. When that can't be found out: yes, the careful answer.
    @Sendable static func isOnNetwork(_ url: URL) -> Bool {
        #if DEBUG
        if let answer = isOnNetworkForTesting.withLock({ $0 }) { return answer }
        #endif
        var fs = statfs()
        return statfs(url.path, &fs) != 0 || fs.f_flags & UInt32(MNT_LOCAL) == 0
    }

    // MARK: - Side effects

    private func suppress(_ urls: [URL]) {
        guard let watchers, !urls.isEmpty else { return }
        watchers.ignore(paths: urls, for: Self.ignoreWindow)
    }

    /// The file moved (trash, untrash, move, move undo, rename, Replace):
    /// its rating / flag record AND its backup chain follow it,
    /// so Revert to Original still finds the true original, and a Replace
    /// victim's chain goes to the Trash with it instead of being merged into
    /// the arriving file's chain.
    private func rekey(_ from: URL, _ to: URL, _ lost: LostBackups) async {
        guard from != to else { return }
        if let metadata { try? await metadata.transfer(from: from, to: to, mode: .move) }
        if let backups, await backups.rekey(from: from, to: to) > 0 { lost.photos += 1 }
    }

    /// What the user set for the old photo while it was in the Trash.
    private func rateTrashed(_ file: ReplacedFile) async {
        guard let metadata, let trashed = file.trashed, let before = await metadata.records(for: [trashed])[trashed] else { return }
        let now = await metadata.withRatedMeanwhile(before, at: file.original)
        if now.rating != before.rating { try? await metadata.setRating(now.rating, for: trashed) }
        if now.flagged != before.flagged { try? await metadata.setFlag(now.flagged, for: trashed) }
    }

    private func starsBack(_ stars: FileRecord?, at url: URL) async {
        if let metadata, let stars { await metadata.giveBack(stars, at: url) }
    }

    /// Before a photo gets its place: the rating store notes its stars for that place, so they are not lost when
    /// Shrike ends before the normal report (`rekey`, `copyMetadata`), which ends the note.
    private func announce(_ staged: [StagedFile]) async {
        guard let metadata else { return }
        for file in staged { try? await metadata.willArrive(file.temp ?? file.from, withStarsOf: file.from, at: file.to) }
    }

    private func didNotArrive(_ staged: [StagedFile]) async {
        guard let metadata else { return }
        for file in staged { try? await metadata.didNotArrive(at: file.to) }
    }

    private func copyMetadata(_ from: URL, _ to: URL) async {
        guard let metadata else { return }
        try? await metadata.transfer(from: from, to: to, mode: .copy)
    }

    /// Often called under `FileWorkGate`: an observer of the notification must not use `queue: .main`,
    /// which makes the post wait for the main thread.
    private func publish(_ change: FileOpsChange) {
        guard !(change.removed.isEmpty && change.added.isEmpty && change.moved.isEmpty && change.errors.isEmpty && change.backupsNotSaved == 0) else { return }
        broadcaster.send(change)
        NotificationCenter.default.post(name: Self.didChangeNotification, object: self,
                                        userInfo: [Self.changeKey: change])
    }

    // MARK: - Helpers (static, pure or read-only)

    private static let log = Logger(subsystem: "app.shrike", category: "fileops")

    /// The rules for the SHAPE of a name, in the order they are checked. nil = the shape is fine.
    /// Also used by Batch on the filled template, so preview and run agree.
    public static func nameProblem(_ stem: String) -> RenameValidation? {
        if stem.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return .empty }
        if stem.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) || $0.value == 0x2028 || $0.value == 0x2029 }) {
            return .controlCharacters
        }
        if stem.contains("/") || stem.contains(":") { return .invalidCharacters }
        if stem.hasPrefix(".") { return .hidden }
        if stem.first?.isWhitespace == true || stem.last?.isWhitespace == true { return .edgeSpace }
        if stem.hasSuffix(".") { return .trailingDot }
        return nil
    }

    static func validate(stem: String, for group: ImageGroup, checkFormat: Bool = true) -> RenameValidation {
        if checkFormat {
            if let problem = nameProblem(stem) { return problem }
        } else {
            // Relaxed (Shrike's own rename back to a real earlier name): only what the file system
            // cannot take is refused.
            if stem.isEmpty { return .empty }
            // ":" is allowed here: a real name may contain it (Finder shows "/"), and a rename back
            // to it must work.
            if stem.contains("/") { return .invalidCharacters }
            if stem.unicodeScalars.contains(where: { $0.value == 0 }) { return .controlCharacters }
        }
        let oldStem = Self.stem(of: group)
        if stem == oldStem { return .unchanged }

        for url in group.allURLs {
            let newName = renamed(url.lastPathComponent, oldStem: oldStem, newStem: stem)
            if NameLength.isTooLong(newName) { return .tooLong }
        }
        for url in group.allURLs {
            let target = url.deletingLastPathComponent()
                .appendingPathComponent(renamed(url.lastPathComponent, oldStem: oldStem, newStem: stem))
            // A case-only change finds the file itself on a case-insensitive volume.
            if exists(target), !sameFile(target, url) { return .nameTaken(target) }
        }
        return .valid
    }

    /// Where the files of `group` will be after `rename(group, toStem:)` (same order as `allURLs`).
    public static func renamedURLs(of group: ImageGroup, toStem newStem: String) -> [URL] {
        let oldStem = stem(of: group)
        return group.allURLs.map {
            $0.deletingLastPathComponent().appendingPathComponent(renamed($0.lastPathComponent, oldStem: oldStem, newStem: newStem))
        }
    }

    /// The group's stem: the primary's name without its extension.
    static func stem(of group: ImageGroup) -> String {
        group.primary.deletingPathExtension().lastPathComponent
    }

    /// `name` with `oldStem` swapped for `newStem`, keeping everything
    /// after it (".JPG", ".CR3.xmp"). A name that doesn't start with the
    /// stem keeps its own extension.
    static func renamed(_ name: String, oldStem: String, newStem: String) -> String {
        let lowerName = name.lowercased()
        let lowerStem = oldStem.lowercased()
        if lowerName.hasPrefix(lowerStem + ".") || lowerName == lowerStem {
            return newStem + String(name.dropFirst(oldStem.count))
        }
        let ext = (name as NSString).pathExtension
        return ext.isEmpty ? newStem : newStem + "." + ext
    }

    /// Names for `names` inside `folder` that are all free: unchanged if
    /// none is taken, else the smallest Finder suffix " n" (n ≥ 2, or one
    /// more than a trailing " n" already in the stem) free for all of them.
    static func freeNames(for names: [String], stem: String, in folder: URL) -> [String] {
        freeNames(for: names, stem: stem, in: folder) { exists($0) }
    }

    /// Same Finder " n" rule, with the caller deciding what is taken (Batch
    /// also counts names claimed by earlier items of the same run).
    public static func freeNames(for names: [String], stem: String, in folder: URL,
                                 isTaken: (URL) -> Bool) -> [String] {
        let exists = isTaken
        if !names.contains(where: { exists(folder.appendingPathComponent($0)) }) { return names }
        let limit = isOnNetwork(folder) ? longestOnNetwork : 255
        var base = stem
        var n = 2
        if let space = stem.lastIndex(of: " "),
           let number = Int(stem[stem.index(after: space)...]), number >= 1,
           stem[stem.index(after: space)...].allSatisfy(\.isASCII) {
            base = String(stem[..<space])
            n = number + 1
        }
        while true {
            // A name close to the limit gives up its last letters for the number.
            var short = base
            var renamedNames: [String]
            repeat {
                let candidate = "\(short) \(n)"
                renamedNames = names.map { renamed($0, oldStem: stem, newStem: candidate) }
                guard renamedNames.contains(where: { NameLength.isTooLong($0, limit: limit) }), short.count > 1 else { break }
                short.removeLast()
            } while true
            if !renamedNames.contains(where: { exists(folder.appendingPathComponent($0)) }) {
                return renamedNames
            }
            n += 1
        }
    }

    /// The name stem that ties files of one shot together (case-insensitive; `IMG_1.CR3.xmp` -> `img_1`).
    static func groupKey(_ name: String) -> String {
        var n = (name as NSString).deletingPathExtension
        let inner = (n as NSString).pathExtension
        if !inner.isEmpty, ImageFormat.isSupported(extension: inner) {
            n = (n as NSString).deletingPathExtension   // IMG_1.CR3.xmp
        }
        return n.lowercased()
    }

    /// Destination files that belong to the same shot as any clash: every
    /// image / sidecar / movie in `folder` whose stem matches a clashing
    /// file's stem (case-insensitive). Clashes come first.
    static func existingGroupFiles(matching clashes: [URL], in folder: URL) -> [URL] {
        let key = groupKey
        let keys = Set(clashes.map { key($0.lastPathComponent) })
        var result = clashes
        // The cheap check first: this runs for every name clash, also in folders with thousands of files.
        let names = ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).filter { keys.contains(key($0)) }
        for name in names.coldSorted() {
            guard ImageFormat.isFolderScanCandidate(folder.appendingPathComponent(name)),
                  !result.contains(where: { $0.lastPathComponent.caseInsensitiveCompare(name) == .orderedSame })
            else { continue }
            result.append(folder.appendingPathComponent(name))
        }
        return result
    }

    package static func mapGroup(_ group: ImageGroup, _ transform: (URL) -> URL) -> ImageGroup {
        ImageGroup(
            primary: transform(group.primary),
            companions: group.companions.map { .init(url: transform($0.url), kind: $0.kind) },
            primaryIsRAW: group.primaryIsRAW)
    }

    /// Move that also handles a case-only rename on a case-insensitive
    /// volume (two steps through a temporary name).
    static func moveFile(from: URL, to: URL,
                         syscall: (String, String) -> Int32 = { renamex_np($0, $1, UInt32(RENAME_EXCL)) }) throws {
        if from.path != to.path, from.path.lowercased() == to.path.lowercased(), sameFile(from, to) {
            let name = from.lastPathComponent           // 52 letters come before it, and 255 bytes are the limit
            let temp = from.deletingLastPathComponent()
                .appendingPathComponent(".shrike-rename-\(UUID().uuidString)-\(name.utf8.count > 180 ? from.pathExtension : name)")
            try twoStepRename(from: from, to: to, temp: temp)
            return
        }
        #if DEBUG
        if let move = moveForTesting.withLock({ $0 }) { return try move(from, to) }
        #endif
        // Never over a file that appeared after the name was checked.
        try renameExclusive(from: from, to: to, syscall: syscall)
    }

    /// The photo is held under a hidden temp name between the two steps. A crash there must not lose
    /// its name: the journal lets a later launch put it back. The entry is dropped only
    /// when the photo is under a real name again: after success, or after a successful rollback.
    /// If the second step and the rollback both fail it stays (the one stranded case).
    static func twoStepRename(from: URL, to: URL, temp: URL, journal: RenameJournal = .shared,
                              move: (URL, URL) throws -> Void = { try FileManager.default.moveItem(at: $0, to: $1) }) throws {
        let id = journal.begin(moves: [(original: from, temporary: temp, final: to as URL?)])
        do { try move(from, temp) } catch { journal.end(id); throw error }
        do { try move(temp, to) } catch {
            do { try move(temp, from) } catch { throw error }   // stranded: keep the journal entry
            journal.end(id)
            throw error
        }
        journal.end(id)
    }

    /// lstat-based: a dangling symlink still "exists" (it has a name).
    static func exists(_ url: URL) -> Bool {
        var st = stat()
        return lstat(url.path, &st) == 0
    }

    static func isDirectory(_ url: URL) -> Bool {
        var isDir: ObjCBool = false
        return FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) && isDir.boolValue
    }

    static func isReadOnlyVolume(_ url: URL) -> Bool {
        (try? url.resourceValues(forKeys: [.volumeIsReadOnlyKey]).volumeIsReadOnly) == true
    }

    static func fileSize(_ url: URL) -> Int64 {
        Int64((try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
    }

    static func sameFile(_ a: URL, _ b: URL) -> Bool {
        let ka = try? a.resourceValues(forKeys: [.fileResourceIdentifierKey]).fileResourceIdentifier
        let kb = try? b.resourceValues(forKeys: [.fileResourceIdentifierKey]).fileResourceIdentifier
        if let ka, let kb { return ka.isEqual(kb) }
        return canonicalPath(a) == canonicalPath(b)
    }

    static func canonicalPath(_ url: URL) -> String {
        url.standardizedFileURL.resolvingSymlinksInPath().path
    }

    static func volumeName(of url: URL) -> String {
        let values = try? url.resourceValues(forKeys: [.volumeLocalizedNameKey, .volumeNameKey])
        return values?.volumeLocalizedName ?? values?.volumeName ?? "this volume"
    }

    /// Test opt-in for the real Trash. Under XCTest `systemTrash` refuses, so a
    /// test that forgets the `trashItem:` seam fails loudly instead of putting
    /// files into the developer's own Trash. Nothing sets this today.
    nonisolated(unsafe) static var allowSystemTrashInTests = false

    @Sendable static func systemTrash(_ url: URL) throws -> URL {
        if ShrikeDataPaths.isRunningTests && !allowSystemTrashInTests {
            preconditionFailure("FileOps.systemTrash called under XCTest for \(url.lastPathComponent): "
                + "pass a fake trash through FileOps(…, trashItem:) so no test touches the real ~/.Trash")
        }
        var resulting: NSURL?
        try FileManager.default.trashItem(at: url, resultingItemURL: &resulting)
        return (resulting as URL?) ?? url
    }

    /// The folder can't be reached. When its disk is not mounted any more, the text names the disk.
    static func unavailable(_ folder: URL) -> FileOpsError {
        if missingDisk(of: folder) != nil, let root = diskRoot(of: folder) { return notConnected(root, folder) }
        return .destinationUnavailable(folder)
    }

    private static func notConnected(_ root: String, _ url: URL) -> FileOpsError {
        .io(url, reason: "The disk “\((root as NSString).lastPathComponent)” is no longer connected.")
    }

    #if DEBUG
    /// Test seam: where disks are mounted. A disk there has its number in the file ".id".
    nonisolated(unsafe) static var volumes = "/Volumes/"
    #endif

    /// "/Volumes/Disk" for a file or folder in there.
    private static func diskRoot(of url: URL) -> String? {
        #if DEBUG
        let path = url.standardizedFileURL.path
        if volumes != "/Volumes/", path.hasPrefix(volumes) { return volumes + path.dropFirst(volumes.count).prefix { $0 != "/" } }
        #endif
        let parts = url.standardizedFileURL.pathComponents          // "/", "Volumes", "Disk", ...
        return parts.count >= 3 && parts[1] == "Volumes" ? "/Volumes/" + parts[2] : nil
    }

    private static func diskRoots(_ folder: URL, _ groups: [ImageGroup]) -> [String] {
        var roots: [String] = []
        func add(_ url: URL) { if let root = diskRoot(of: url), !roots.contains(root) { roots.append(root) } }
        add(folder)
        for group in groups { add(group.primary) }
        return roots
    }

    /// The disk at `root` is not connected, or it is another one than in `disks`. Its number
    /// is asked only when it had one then.
    private static func isAway(_ root: String, _ disks: [String]) -> Bool {
        guard exists(URL(fileURLWithPath: root)) else { return true }
        let key = root + "\n"
        for disk in disks where disk.hasPrefix(key) { return disk != key + (diskNumber(root) ?? "") }
        return false
    }

    /// The volume's UUID, asked with a new URL: the old one remembers it.
    private static func diskNumber(_ root: String) -> String? {
        #if DEBUG
        if volumes != "/Volumes/" { return try? String(contentsOfFile: root + "/.id", encoding: .utf8) }
        #endif
        return (try? URL(fileURLWithPath: root).resourceValues(forKeys: [.volumeUUIDStringKey]))?.volumeUUIDString
    }

    /// The name of the disk `folder` is on, when that disk is not mounted.
    package static func missingDisk(of folder: URL) -> String? {
        guard let root = diskRoot(of: folder), !exists(URL(fileURLWithPath: root)) else { return nil }
        return (root as NSString).lastPathComponent
    }

    /// `map` for a step between two folders: "no such file" is about the photo only while both folders are there.
    static func map(_ error: any Error, from: URL, to: URL) -> FileOpsError {
        let mapped = map(error, url: from)
        guard case .notFound = mapped else { return mapped }
        for folder in [to, from].map({ $0.deletingLastPathComponent() }) where !isDirectory(folder) { return unavailable(folder) }
        return mapped
    }

    /// Maps a Foundation / POSIX error to `FileOpsError`.
    package static func map(_ error: any Error, url: URL, trashing: Bool = false) -> FileOpsError {
        if let own = error as? FileOpsError { return own }
        if BackupStore.isOutOfSpace(error) { return .diskFull(url) }
        let ns = error as NSError
        if ns.domain == NSCocoaErrorDomain {
            switch ns.code {
            case NSFeatureUnsupportedError where trashing:
                return .noTrash(volumeName: volumeName(of: url), url: url)
            case NSFileNoSuchFileError, NSFileReadNoSuchFileError:
                return .notFound(url)
            case NSFileWriteNoPermissionError, NSFileReadNoPermissionError:
                return .permissionDenied(url)
            case NSFileWriteVolumeReadOnlyError:
                return .readOnlyVolume(url)
            case NSFileWriteFileExistsError:
                return .nameTaken(url)
            default:
                if let underlying = ns.userInfo[NSUnderlyingErrorKey] as? NSError,
                   underlying.domain == NSPOSIXErrorDomain {
                    return map(underlying, url: url, trashing: trashing)
                }
            }
        }
        if ns.domain == NSPOSIXErrorDomain {
            switch Int32(ns.code) {
            case ENOENT: return .notFound(url)
            case EACCES, EPERM: return .permissionDenied(url)
            case EROFS: return .readOnlyVolume(url)
            case EEXIST: return .nameTaken(url)
            // The system's own texts for these are "The operation couldn't be completed. Input/output error".
            case EIO: return .io(url, reason: "The disk could not read or write the file.")
            case ENXIO, ENODEV, ENOTCONN, ESTALE, ETIMEDOUT, EHOSTDOWN, EHOSTUNREACH:
                return .io(url, reason: "The disk is no longer connected.")
            case EFBIG: return .io(url, reason: "The file is too big for this disk.")
            case ENAMETOOLONG: return .io(url, reason: "The name is too long for this disk.")
            default: break
            }
        }
        return .io(url, reason: ns.localizedDescription)
    }
}

// MARK: - Stars of a photo that was not replaced after all

extension MetadataStore {
    /// The photo `willReplace` was called for is still at `url`, or is there again: it has `stars`, what
    /// `records(for:)` said before that call. The store finds them by the photo's size and date. That is
    /// not enough when another app saved the photo meanwhile, nor when the photo that replaced it was the
    /// same one from the card again.
    package func giveBack(_ before: FileRecord, at url: URL) async {
        let stars = withRatedMeanwhile(before, at: url)
        try? await rekey(from: url, to: url)        // it is not being replaced any more
        guard await records(for: [url])[url] != stars else { return }
        try? await setRating(stars.rating, for: url)
        try? await setFlag(stars.flagged, for: url)
    }
}

// MARK: - Broadcaster

/// Fan-out of `FileOpsChange` to any number of `AsyncStream`s.
private final class ChangeBroadcaster: Sendable {
    private let continuations =
        OSAllocatedUnfairLock<[UUID: AsyncStream<FileOpsChange>.Continuation]>(initialState: [:])

    func subscribe() -> AsyncStream<FileOpsChange> {
        let (stream, continuation) = AsyncStream<FileOpsChange>.makeStream(bufferingPolicy: .unbounded)
        let id = UUID()
        continuations.withLock { $0[id] = continuation }
        continuation.onTermination = { [weak self] _ in
            _ = self?.continuations.withLock { $0.removeValue(forKey: id) }
        }
        return stream
    }

    func send(_ change: FileOpsChange) {
        for continuation in continuations.withLock({ Array($0.values) }) {
            continuation.yield(change)
        }
    }

    deinit {
        for continuation in continuations.withLock({ Array($0.values) }) { continuation.finish() }
    }
}

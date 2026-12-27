//
//  LosslessRotator.swift
//  ShrikeEdit
//
//  Lossless rotate / flip by rewriting ONLY the orientation metadata.
//  The compressed image data is copied through untouched by
//  `CGImageDestinationCopyImageSource`, so there is no generation loss —
//  this is what Preview and Photos do for JPEG/HEIC.
//
//  Flow per call:
//    1. Check the file is a single-frame JPEG / HEIC / HEIF / TIFF / PNG
//       (by content, not extension) and not a camera RAW.
//    2. New orientation = current ∘ op (D4 table in Orientation.swift).
//    3. Copy the image source to a temp file in the same folder with the
//       new orientation (EXIF, TIFF and XMP orientation all updated).
//    4. Stop when another app changed the file since step 1.
//    5. Back up the original (BackupStore, reason .rotate). No backup →
//       no overwrite.
//    6. Check again, then atomic replace over the original.
//

import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers
import ShrikeCore
import ShrikeIO

/// Errors surfaced from `LosslessRotator`.
public enum LosslessRotateError: Error, Sendable, Equatable {
    /// Not a single-frame JPEG / HEIC / TIFF / PNG (RAW, GIF, multi-page…).
    /// The UI must not fall back to a lossy re-encode for these silently.
    case unsupportedFormat
    /// Source file vanished between enumeration and rotate.
    case sourceMissing
    /// The pre-rotate backup failed; the file was not touched.
    case backupFailed(underlying: String)
    /// Atomic rename over the original failed.
    case atomicReplaceFailed(underlying: String)
    /// ImageIO couldn't copy the source with the new orientation.
    case transformFailed(underlying: String)
    /// The photo's folder can't be written: found by error code.
    case permissionDenied
    case readOnlyDisk
    case diskFull
    /// Another app changed the photo while it was being rotated; its version was kept.
    case changedMeanwhile
}

/// What the user reads: a full sentence, and the same as a phrase for after a colon.
extension LosslessRotateError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .unsupportedFormat: return "This kind of file can't be rotated without losing quality."
        case .sourceMissing: return "The photo no longer exists."
        case .backupFailed: return "The photo was not rotated, because \(failureReason ?? "it could not be backed up")."
        case .atomicReplaceFailed: return "The rotated photo could not be saved."
        case .transformFailed: return "The photo could not be rotated."
        case .permissionDenied: return "You don't have permission to change this photo."
        case .readOnlyDisk: return "The photo is on a read-only disk."
        case .diskFull: return "The disk is full."
        case .changedMeanwhile: return "The photo was changed while Shrike was rotating it. It was not rotated."
        }
    }

    public var failureReason: String? {
        switch self {
        case .unsupportedFormat: return "this kind of file can't be rotated without losing quality"
        case .sourceMissing: return "the file no longer exists"
        case .backupFailed(let text): return text.hasPrefix("insufficientSpace(")        // our own case name
            ? "the disk with Shrike's backups is full" : "Shrike could not back it up"
        case .atomicReplaceFailed: return "the rotated photo could not be saved"
        case .transformFailed: return "the file could not be rewritten"
        case .permissionDenied: return "you don't have permission"
        case .readOnlyDisk: return "the disk is read-only"
        case .diskFull: return "the disk is full"
        case .changedMeanwhile: return "the photo was changed at the same moment"
        }
    }

    /// The plain cause behind a failed write, else `other`.
    static func write(_ error: any Error, _ url: URL, else other: LosslessRotateError) -> LosslessRotateError {
        switch FileOps.map(error, url: url) {
        case .permissionDenied: return .permissionDenied
        case .readOnlyVolume: return .readOnlyDisk
        case .diskFull: return .diskFull
        default: return other
        }
    }
}

/// What a lossless rotate did — enough for an Undo button.
/// A class, like `BatchItemResult`: every field is a constant.
public final class LosslessRotateResult: Sendable, Equatable {
    public let url: URL
    public let oldOrientation: ExifOrientation
    public let newOrientation: ExifOrientation
    /// Copy of the file as it was before the rotate.
    public let backup: BackupRecord
    /// The file right after the write, before anybody else could touch it.
    public let written: FileStamp?

    init(url: URL, oldOrientation: ExifOrientation, newOrientation: ExifOrientation, backup: BackupRecord, written: FileStamp? = nil) {
        self.written = written
        self.url = url
        self.oldOrientation = oldOrientation
        self.newOrientation = newOrientation
        self.backup = backup
    }

    public static func == (a: LosslessRotateResult, b: LosslessRotateResult) -> Bool {
        a.url == b.url && a.oldOrientation == b.oldOrientation && a.newOrientation == b.newOrientation
            && a.backup == b.backup
    }
}

/// Lossless (metadata-only) rotator for JPEG, HEIC/HEIF, TIFF and PNG.
public actor LosslessRotator {

    public nonisolated let backupStore: BackupStore

    /// Test seams: run just before the backup, and between the backup and the replace.
    private let beforeBackup: (@Sendable (URL) throws -> Void)?
    private let beforeCommit: (@Sendable (URL) throws -> Void)?

    public init(backupStore: BackupStore = BackupStore.shared) {
        self.init(backupStore: backupStore, beforeBackup: nil, beforeCommit: nil)
    }

    init(backupStore: BackupStore, beforeBackup: (@Sendable (URL) throws -> Void)? = nil,
         beforeCommit: (@Sendable (URL) throws -> Void)?) {
        self.backupStore = backupStore
        self.beforeBackup = beforeBackup
        self.beforeCommit = beforeCommit
    }

    // MARK: - Capability

    /// True when `url` can be rotated losslessly: a single-frame JPEG,
    /// HEIC/HEIF, TIFF or PNG by content, and not a camera RAW (DNG is
    /// TIFF-based, so the RAW check matters). Reads the file header.
    public static func isSupported(_ url: URL) -> Bool {
        guard !ImageFormat.isCameraRAW(url) else { return false }
        NetworkDate.settle(url)
        guard let src = CGImageSourceCreateWithURL(url as CFURL,
                                                   [kCGImageSourceShouldCache: false] as CFDictionary),
              CGImageSourceGetCount(src) == 1,
              let typeID = CGImageSourceGetType(src) as String?,
              let type = UTType(typeID),
              !type.conforms(to: .rawImage)
        else { return false }
        if let heics = UTType("public.heics"), type.conforms(to: heics) { return false }
        return type.conforms(to: .jpeg) || type.conforms(to: .heic) || type.conforms(to: .heif)
            || type.conforms(to: .tiff) || type.conforms(to: .png)
    }

    // MARK: - Operations

    /// Rotate `url` in place by `quarters` clockwise quarter turns (`+1` =
    /// 90° CW, `-1` = 90° CCW, `2` = 180°).
    @discardableResult
    public func rotate(url: URL, quarters: Int) async throws -> LosslessRotateResult {
        try await apply(.rotate(quarters: quarters), to: url)
    }

    /// Mirror `url` in place, left↔right (`horizontal: true`) or top↔bottom.
    @discardableResult
    public func flip(url: URL, horizontal: Bool) async throws -> LosslessRotateResult {
        try await apply(horizontal ? .flipHorizontal : .flipVertical, to: url)
    }

    /// Apply `op` to the displayed image by rewriting the orientation tag. `asSeen`: the
    /// file the window means; another one that has its name by now is not turned.
    @discardableResult
    public func apply(_ op: OrientationOp, to shownURL: URL, asSeen: FileStamp? = nil) async throws -> LosslessRotateResult {
        // Through a symbolic link the real photo is rotated, next to where it is; the link stays.
        let url = SymbolicLink.realFile(of: shownURL)
        let activeWork = ActiveWork.shared.begin(kind: .rotateWrite, detail: url.lastPathComponent)
        defer { ActiveWork.shared.end(activeWork) }
        try Task.checkCancellation()
        let fm = FileManager.default
        guard fm.fileExists(atPath: url.path) else { throw LosslessRotateError.sourceMissing }
        try FileOps.checkCanChange(url)
        NetworkDate.settle(url)
        let asRead = FileStamp(of: url)       // taken before the first byte is read
        // Not the date: the settling can have changed it.
        if let asSeen, let now = FileStamp(of: shownURL), now.inode != asSeen.inode || now.size != asSeen.size { throw LosslessRotateError.changedMeanwhile }
        guard Self.isSupported(url),
              let src = CGImageSourceCreateWithURL(url as CFURL, nil),
              let type = CGImageSourceGetType(src)
        else { throw LosslessRotateError.unsupportedFormat }

        let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any]
        let old = ExifOrientation(properties: props)
        let new = old.applying(op)

        TemporaryFileSweeper.sweep(in: url.deletingLastPathComponent())   // old crash leftovers
        let tmp = url.deletingLastPathComponent().appendingPathComponent(
            TemporaryFileSweeper.hiddenTempName(for: url.lastPathComponent, marker: "shrikerotate"))
        defer { try? fm.removeItem(at: tmp) }

        guard let dest = CGImageDestinationCreateWithURL(tmp as CFURL, type, 1, nil) else {
            // ImageIO doesn't say why; the usual reason is a folder that can't be written.
            let folder = url.deletingLastPathComponent()
            let code = access(folder.path, W_OK) == 0 ? 0 : errno
            throw LosslessRotateError.write(NSError(domain: NSPOSIXErrorDomain, code: Int(code)), folder,
                                            else: .transformFailed(underlying: "destination create failed"))
        }
        let options: [CFString: Any] = [
            kCGImageDestinationOrientation: new.rawValue,
            kCGImageDestinationMergeMetadata: true,
        ]
        var cfError: Unmanaged<CFError>?
        guard CGImageDestinationCopyImageSource(dest, src, options as CFDictionary, &cfError) else {
            guard let error = cfError?.takeRetainedValue() else { throw LosslessRotateError.transformFailed(underlying: "unknown") }
            throw LosslessRotateError.write(error, url, else: .transformFailed(underlying: "\(error)"))
        }
        // Belt and braces: the written file must carry the new tag.
        guard let check = CGImageSourceCreateWithURL(tmp as CFURL, nil),
              ExifOrientation(properties: CGImageSourceCopyPropertiesAtIndex(check, 0, nil)
                              as? [CFString: Any]) == new
        else {
            throw LosslessRotateError.transformFailed(underlying: "orientation not written")
        }
        try Task.checkCancellation()
        // The backup is copied and compared before the turn; `backup` checks it again.
        var ready = FileStamp(of: url) == asRead ? try? await backupStore.prepareBackup(url) : nil
        defer { if let ready { backupStore.discard(ready) } }
        await FileWorkGate.shared.enter(.rotate, at: url)
        defer { FileWorkGate.shared.leave() }
        try beforeBackup?(url)
        guard FileStamp(of: url) == asRead else { throw LosslessRotateError.changedMeanwhile }

        let record: BackupRecord
        do {
            let copy = ready
            ready = nil
            record = try await backupStore.backup(url, using: copy, reason: .rotate)
        } catch {
            guard FileStamp(of: url) == asRead else { throw LosslessRotateError.changedMeanwhile }
            throw LosslessRotateError.backupFailed(underlying: "\(error)")
        }

        try Task.checkCancellation()
        try beforeCommit?(url)
        // Again: a version saved during the backup is in no backup.
        guard FileStamp(of: url) == asRead else { throw LosslessRotateError.changedMeanwhile }

        do {
            try FileOps.replace(url, with: tmp)
        } catch {
            if let lost = await backupStore.bringBackIfGone(record) { throw lost }
            throw LosslessRotateError.write(error, url, else: .atomicReplaceFailed(underlying: "\(error)"))
        }
        await backupStore.noteWritten(url)   // the chain applies only while the file looks like this
        NetworkDate.settle(url)
        return LosslessRotateResult(url: shownURL, oldOrientation: old, newOrientation: new, backup: record, written: FileStamp(of: shownURL))
    }

    /// Undo a rotate by restoring the pre-rotate backup (byte-exact). `left`: only over this file. Returns
    /// how many photos' backup information could not be saved (0 or 1, `BackupStore.restoreReporting`),
    /// and the file as it is then.
    @discardableResult
    public func undo(_ result: LosslessRotateResult, over left: FileStamp? = nil) async throws -> (notSaved: Int, now: FileStamp?) {
        let activeWork = ActiveWork.shared.begin(kind: .rotateWrite, detail: result.url.lastPathComponent)
        defer { ActiveWork.shared.end(activeWork) }
        await FileWorkGate.shared.enter(.restore, at: result.url)
        defer { FileWorkGate.shared.leave() }
        if let left, FileStamp(of: result.url) != left { throw LosslessRotateError.changedMeanwhile }
        return try await (backupStore.restoreUnderGate(result.backup).notSaved, FileStamp(of: result.url))
    }
}

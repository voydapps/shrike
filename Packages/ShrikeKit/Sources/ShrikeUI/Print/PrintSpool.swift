//
//  PrintSpool.swift
//  ShrikeUI
//
//  The compact copies a print job draws from. Every photo is decoded once,
//  before the print panel opens; what the paper can show is encoded and
//  written to one temporary file, and the pixels are let go. Drawing a page
//  reads that photo's copy and nothing else, so drawing never waits for the
//  original's disk, and only one page's pixels are in memory at a time.
//  (CoreGraphics itself keeps the compressed data of every page it drew
//  until the job ends: 14 to 22 MB for a photo of 24 megapixels.)
//
//  The file holds the user's photos, so nothing of it may stay behind:
//
//  * It is taken off the disk's directory (`unlink`) right after it was
//    made, before anything is written to it. From then on it has no name:
//    no other app can open it, and the system frees it when Shrike closes
//    it or ends in any way, also by a crash or a forced quit. There is
//    nothing to clean up at the next launch.
//  * It is made for this user only (0600), in the user's own temporary
//    folder.
//

import CoreGraphics
import Darwin
import Foundation
import ImageIO
import ShrikeCore
import UniformTypeIdentifiers
import os

// MARK: - The file

final class PrintSpool: Sendable {

    enum Failure: Error, Equatable {
        /// The temporary disk is full, or would be nearly full.
        case noRoom
        case cannotWrite
        /// The job ended meanwhile.
        case closed
        /// No photo could be read for `PrintWait.timeout`.
        case timedOut
    }

    /// One photo's copy in the file.
    struct Copy: Sendable, Equatable {
        let offset: Int64
        let length: Int
        /// The photo's real size (the copy may have fewer pixels).
        let sourceSize: CGSize
    }

    /// Space left free on the disk: macOS runs badly on a full one. Less for
    /// a few photos, so a nearly full Mac still prints one.
    static func reserve(photos: Int) -> Int64 { min(1_000_000_000, 100_000_000 * Int64(max(1, photos))) }

    /// What macOS can give this file: what is free, or, when that is more,
    /// what it can free by itself (caches, old local backups). Reads the disk.
    @Sendable static func freeSpace(of folder: URL) -> Int64 {
        var disk = statfs()
        let free = statfs(folder.path, &disk) == 0 ? Int64(clamping: disk.f_bavail) * Int64(disk.f_bsize) : Int64.max
        let key = URLResourceKey.volumeAvailableCapacityForImportantUsageKey
        return max(free, (try? folder.resourceValues(forKeys: [key]))?.volumeAvailableCapacityForImportantUsage ?? 0)
    }

    private struct State {
        var file: Int32
        var end: Int64 = 0
        /// Free space before the first copy; read then, off the main thread.
        var free: Int64?
    }
    private let state: OSAllocatedUnfairLock<State>
    private let reserve: Int64
    private let folder: URL
    private let freeSpace: @Sendable (URL) -> Int64

    /// `freeSpace`: test seam for a full disk.
    init(photos: Int, folder: URL = ShrikeDataPaths.fallbackDirectory,
         freeSpace: @escaping @Sendable (URL) -> Int64 = PrintSpool.freeSpace) throws {
        // Exists in the app; under tests it is the private test folder.
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let path = folder.appendingPathComponent("shrike-print-\(UUID().uuidString)").path
        let file = open(path, O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, S_IRUSR | S_IWUSR)
        guard file >= 0 else { throw errno == ENOSPC ? Failure.noRoom : Failure.cannotWrite }
        guard unlink(path) == 0 else {
            Darwin.close(file)
            throw Failure.cannotWrite
        }
        state = OSAllocatedUnfairLock(initialState: State(file: file))
        reserve = Self.reserve(photos: photos)
        self.folder = folder
        self.freeSpace = freeSpace
    }

    deinit { close() }

    /// Gives the disk space back now. Safe to call more than once; a write
    /// still on its way fails with `.closed`.
    func close() {
        state.withLock { s in
            if s.file >= 0 { Darwin.close(s.file) }
            s.file = -1
        }
    }

    func append(_ data: Data, sourceSize: CGSize) throws -> Copy {
        try state.withLock { s in
            guard s.file >= 0 else { throw Failure.closed }
            let free = s.free ?? freeSpace(folder)
            s.free = free
            guard free - s.end - Int64(data.count) >= reserve else { throw Failure.noRoom }
            let start = s.end
            var written = 0
            try data.withUnsafeBytes { raw in
                while written < raw.count {
                    let n = pwrite(s.file, raw.baseAddress! + written, raw.count - written, start + Int64(written))
                    if n < 0, errno == EINTR { continue }
                    guard n > 0 else { throw errno == ENOSPC || errno == EDQUOT ? Failure.noRoom : Failure.cannotWrite }
                    written += n
                }
            }
            // The next copy starts on a memory page, as mapping needs it.
            let page = Int64(getpagesize())
            s.end = (start + Int64(data.count) + page - 1) / page * page
            return Copy(offset: start, length: data.count, sourceSize: sourceSize)
        }
    }

    /// nil after `close()`, or when the disk fails.
    func image(_ copy: Copy) -> CGImage? {
        guard copy.length > 0 else { return nil }
        // Mapped, not read into memory: the print context holds on to the
        // data of the pages it drew, and mapped pages of a file are the
        // system's to drop. Measured with 30 turned photos of 24 megapixels:
        // a peak of 1.3 to 1.4 GB instead of 1.7. A mapping stays valid
        // after `close()`.
        let mapped = state.withLock { s -> Data? in
            guard s.file >= 0, let start = mmap(nil, copy.length, PROT_READ, MAP_PRIVATE, s.file, copy.offset),
                  start != MAP_FAILED else { return nil }
            return Data(bytesNoCopy: start, count: copy.length, deallocator: .custom { munmap($0, $1) })
        }
        guard let data = mapped else { return nil }
        // Not decoded here: a print context takes JPEG data as it is.
        return PrintCopy.image(from: data)
    }

    /// Bytes written so far.
    var size: Int64 { state.withLock { $0.end } }

#if DEBUG
    /// Test seam: the file's names, mode and size as the system sees them;
    /// nil once it is closed.
    var fileStatusForTesting: (names: Int, mode: UInt16, bytes: Int64)? {
        state.withLock { s in
            var info = stat()
            guard s.file >= 0, fstat(s.file, &info) == 0 else { return nil }
            return (Int(info.st_nlink), info.st_mode & 0o777, info.st_size)
        }
    }
#endif
}

// MARK: - The copies

/// How a photo is stored for printing.
///
/// * Up to 8 bits: JPEG at quality 1.0. ImageIO keeps the full colour
///   resolution (4:4:4) only at exactly 1.0; at 0.99 it halves it. The
///   largest error measured on a photograph is 6 of 255 levels, and a print
///   job takes the JPEG data as it is, which is also faster than pixels.
/// * More than 8 bits: HEIC with 10 bits at quality 1.0, the largest error
///   measured is 0.6 of 255 levels, at about a quarter of a lossless file.
/// * What those formats can't hold: TIFF, lossless.
///
/// The colour profile goes into the copy, the photo's other data (place,
/// camera, names) does not: a JPEG passes into "Save as PDF" with all it holds.
enum PrintCopy {

    static func encode(_ image: CGImage) -> Data? {
        let quality = [kCGImageDestinationLossyCompressionQuality: 1.0] as CFDictionary
        if image.bitsPerComponent <= 8 {
            if let data = write(image, .jpeg, quality) { return data }
        } else if image.colorSpace?.model == .rgb, let data = write(image, .heic, quality) {
            return data
        }
        return write(image, .tiff, [kCGImagePropertyTIFFDictionary: [kCGImagePropertyTIFFCompression: 5]] as CFDictionary)
    }

    /// nil also when the written copy does not come back as it should.
    private static func write(_ image: CGImage, _ type: UTType, _ options: CFDictionary) -> Data? {
        let data = NSMutableData()
        guard let target = CGImageDestinationCreateWithData(data, type.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(target, image, options)
        guard CGImageDestinationFinalize(target), let back = Self.image(from: data as Data),
              back.width == image.width, back.height == image.height,
              back.colorSpace?.model == image.colorSpace?.model,
              back.bitsPerComponent >= min(image.bitsPerComponent, 10) else { return nil }
        return data as Data
    }

    static func image(from data: Data) -> CGImage? {
        let options = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithData(data as CFData, options) else { return nil }
        return CGImageSourceCreateImageAtIndex(source, 0, options)
    }

    /// `image` ready to be stored: at most `longEdge` pixels long, opaque
    /// (transparent parts white, as on paper), 8 or 16 bits, in its own
    /// colour space where CoreGraphics can draw into that, else Display P3.
    static func flattened(_ image: CGImage, longEdge: Int) -> CGImage? {
        let long = max(image.width, image.height)
        let hasAlpha = ![.none, .noneSkipLast, .noneSkipFirst].contains(image.alphaInfo)
        let isFloat = image.bitmapInfo.contains(.floatComponents)
        var space = image.colorSpace ?? CGColorSpace(name: CGColorSpace.sRGB)!
        let keepsSpace = space.supportsOutput && !isFloat
            && (space.model == .rgb || space.model == .monochrome || (space.model == .cmyk && !hasAlpha))
        let plain = image.bitsPerComponent == 8 || image.bitsPerComponent == 16
        if longEdge >= long, keepsSpace, !hasAlpha, plain { return image }
        if !keepsSpace { space = CGColorSpace(name: CGColorSpace.displayP3)! }

        let scale = longEdge < long ? Double(longEdge) / Double(long) : 1
        let size = CGRect(x: 0, y: 0, width: max(1, (Double(image.width) * scale).rounded()),
                          height: max(1, (Double(image.height) * scale).rounded()))
        let deep = image.bitsPerComponent > 8 || isFloat
        let alpha: CGImageAlphaInfo = space.model == .rgb ? .noneSkipLast : .none
        guard let context = CGContext(
            data: nil, width: Int(size.width), height: Int(size.height), bitsPerComponent: deep ? 16 : 8, bytesPerRow: 0,
            space: space, bitmapInfo: alpha.rawValue | (deep ? CGBitmapInfo.byteOrder16Little.rawValue : 0)) else { return nil }
        if hasAlpha {
            // White in the space's own numbers (never CMYK here).
            let white = [CGFloat](repeating: 1, count: space.numberOfComponents + 1)
            if let color = CGColor(colorSpace: space, components: white) { context.setFillColor(color) }
            context.fill(size)
        }
        context.interpolationQuality = .high
        context.draw(image, in: size)
        return context.makeImage()
    }
}

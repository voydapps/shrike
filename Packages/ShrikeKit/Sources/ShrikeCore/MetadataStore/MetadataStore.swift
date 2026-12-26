//
//  MetadataStore.swift
//  ShrikeCore
//
//  Ratings and flags. SQLite via GRDB.
//
//  Identity: user metadata is keyed by the file's canonical
//  path (`CanonicalPath.key` — case-folded on case-insensitive volumes).
//  Size and dates are NOT part of the key, so an in-place save keeps the
//  rating. A row makes room only for a photo that provably is another one
//  (SameFile.swift), and is then kept in `set_aside` (SetAside.swift).
//  Renames / moves done by Shrike call `rekey(from:to:)` (or
//  `transfer(…, mode: .move)`); copies call `copyMetadata(from:to:)` (or
//  `transfer(…, mode: .copy)`); a Replace calls `willReplace(_:)` first.
//
//  Rating and flag are also mirrored into extended attributes on the file
//  (`app.shrike.rating` = "0"…"5", `app.shrike.flag`
//  = "1"/"0") so files moved in Finder keep them: when the DB has no row
//  for a path, the xattrs are read instead. Writing xattrs is gated by
//  `Prefs.metadataWriteFileAttributes` (default on).
//
//  Tags are Finder tags on the file (FinderTags in ShrikeIO).
//  The old `file_tags` table is dropped by migration v3; `tags(for:)` now
//  reads the file's Finder tags.
//
//  Persistence: `openWithFallback` never silently swaps in a
//  temp DB — the returned store says `isPersistent == false` and carries
//  `openError`, so the UI can warn that ratings won't survive a relaunch.
//

import Foundation
import GRDB
import os

public struct MetadataPersistenceStatus: Sendable {
    public let isPersistent: Bool
    public let primaryURL: URL?
    public let errorDescription: String?
}

public struct MetadataRecoveryResult: Sendable {
    public let metadataCount: Int
}

// MARK: - Errors

public enum MetadataStoreError: Error, Sendable {
    case urlNotFileScheme
    case contentHashUnavailable
    case conflictingValuesForCanonicalPath
}

/// Rating and flag of one file, as the grid shows them.
public struct FileRecord: Sendable, Hashable {
    /// 0…5.
    public var rating: Int
    public var flagged: Bool

    public init(rating: Int = 0, flagged: Bool = false) {
        self.rating = rating
        self.flagged = flagged
    }
}

/// Actual records immediately before and after one committed field update.
/// SQLite changes are atomic; file extended attributes are best-effort mirrors.
public struct MetadataWriteResult: Sendable {
    public let previous: [URL: FileRecord]
    public let new: [URL: FileRecord]
}

/// Header values used for sorting, cached per file version.
public struct ImageHeaderInfo: Sendable, Equatable {
    /// EXIF DateTimeOriginal (with its offset when present).
    public var dateCaptured: Date?
    public var pixelWidth: Int?
    public var pixelHeight: Int?

    public init(dateCaptured: Date? = nil, pixelWidth: Int? = nil, pixelHeight: Int? = nil) {
        self.dateCaptured = dateCaptured
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
    }

    /// Reads the header only (`CGImageSourceCopyPropertiesAtIndex`, no
    /// decode). Nil when the file can't be opened as an image.
    public static func read(_ url: URL) -> ImageHeaderInfo? {
        guard let info = try? PhotoInfo.readSync(url) else { return nil }
        return ImageHeaderInfo(dateCaptured: info.dateTaken, pixelWidth: info.pixelWidth,
                               pixelHeight: info.pixelHeight)
    }
}

/// How `transfer(from:to:mode:)` treats the source's record.
public enum TransferMode: Sendable, Hashable {
    /// Destination gets a duplicate; the source keeps its own.
    case copy
    /// The record moves to the destination.
    case move
}

// MARK: - Actor

public actor MetadataStore {

    private(set) var writer: DatabaseQueue
    let writeFileAttributes: @Sendable () -> Bool
    private var headersPruned = false
    /// Rated photos whose header is still to be read (`addProof`).
    var proofQueue: [String: URL] = [:]
    var proofTask: Task<Void, Never>?
    /// Paths whose photo is being replaced (`willReplace`) until the new file is reported.
    var replacing: Set<String> = []
    /// What the user set for a photo while it was being replaced. It counts more than what the photo had before
    /// (`withRatedMeanwhile`), and is forgotten when the Replace ends.
    var ratedMeanwhile: [String: (rating: Int?, flagged: Bool?)] = [:]
    /// Paths whose old photo is in the Trash, with its stars, until the Replace ends (`noteRatings`).
    var noting: Set<String> = []
    /// Rows written for photos that are about to arrive (`willArrive`).
    var announced: [String: Announced] = [:]

    /// Rows per `IN (…)` query in batched reads.
    static let batchChunk = 500

    /// False when this store lives somewhere that won't survive a relaunch
    /// (temp folder or memory fallback). The UI should warn once.
    private nonisolated let status: OSAllocatedUnfairLock<MetadataPersistenceStatus>
    public nonisolated var isPersistent: Bool { persistenceStatus.isPersistent }
    /// Why the preferred database couldn't be opened, if it couldn't.
    public nonisolated var openError: String? { persistenceStatus.errorDescription }
    public nonisolated var persistenceStatus: MetadataPersistenceStatus { status.withLock { $0 } }

    /// Opens (or creates) the SQLite database at `databaseURL`. Parent
    /// directory is created if missing — the caller typically passes a
    /// path under `~/Library/Application Support/app.shrike/`.
    public init(
        databaseURL: URL,
        isPersistent: Bool = true,
        openError: String? = nil,
        writeFileAttributes: @escaping @Sendable () -> Bool = { Prefs.metadataWriteFileAttributes },
        recoveryPrimaryURL: URL? = nil
    ) throws {
        let fm = FileManager.default
        let parent = databaseURL.deletingLastPathComponent()
        try fm.createDirectory(at: parent, withIntermediateDirectories: true)

        var config = Configuration()
        config.foreignKeysEnabled = true
        self.writer = try DatabaseQueue(path: databaseURL.path, configuration: config)
        self.status = OSAllocatedUnfairLock(initialState: MetadataPersistenceStatus(
            isPersistent: isPersistent, primaryURL: recoveryPrimaryURL ?? (isPersistent ? databaseURL : nil),
            errorDescription: openError))
        self.writeFileAttributes = writeFileAttributes

        try Self.runMigrations(on: self.writer)
    }

    /// In-memory store: nothing survives the process. Last-resort fallback.
    public init(
        inMemoryWithError openError: String?,
        writeFileAttributes: @escaping @Sendable () -> Bool = { Prefs.metadataWriteFileAttributes },
        recoveryPrimaryURL: URL? = nil
    ) throws {
        var config = Configuration()
        config.foreignKeysEnabled = true
        self.writer = try DatabaseQueue(configuration: config)
        self.status = OSAllocatedUnfairLock(initialState: MetadataPersistenceStatus(
            isPersistent: false, primaryURL: recoveryPrimaryURL, errorDescription: openError))
        self.writeFileAttributes = writeFileAttributes
        try Self.runMigrations(on: self.writer)
    }

    /// Open `primary`; if that fails, open `fallback` (then memory) and
    /// mark the store non-persistent with the reason. Never crashes.
    public static func openWithFallback(primary: URL, fallback: URL?) -> MetadataStore {
        do {
            return try MetadataStore(databaseURL: primary)
        } catch {
            let reason = "\(error.localizedDescription) (\(primary.path))"
            ShrikeSignposts.decode.event("metadataInitFailed", "\(reason)")
            if let fallback,
               let store = try? MetadataStore(databaseURL: fallback, isPersistent: false,
                                              openError: reason, recoveryPrimaryURL: primary) {
                return store
            }
            // In-memory DatabaseQueue creation only fails on OOM.
            return try! MetadataStore(inMemoryWithError: reason, recoveryPrimaryURL: primary)
        }
    }

    /// Reconnect this same service object. The actor stays occupied while
    /// both queues drain and the merge commits, so no session write can fall
    /// between migration and reconnect. Newer timestamp wins, including
    /// explicit zero/false; ties prefer this session.
    /// The fallback remains intact on every failure and is not deleted.
    public func retryPersistentStore() throws -> MetadataRecoveryResult {
        let prior = persistenceStatus
        guard !prior.isPersistent else { return MetadataRecoveryResult(metadataCount: 0) }
        guard let primary = prior.primaryURL else { throw MetadataStoreError.urlNotFileScheme }
        do {
            try FileManager.default.createDirectory(at: primary.deletingLastPathComponent(), withIntermediateDirectories: true)
            let recovered = try DatabaseQueue(path: primary.path)
            try Self.runMigrations(on: recovered)
            let snapshot = try writer.read { db in
                (try Row.fetchAll(db, sql: "SELECT * FROM file_metadata"),
                 try Row.fetchAll(db, sql: "SELECT * FROM header_cache"),
                 try Row.fetchAll(db, sql: "SELECT * FROM set_aside"))
            }
            try recovered.write { db in
                let names = StoredRecord.columns.components(separatedBy: ", ") + ["updated_at"]
                for (table, conflict, rows) in [("file_metadata", "path", snapshot.0),
                                                ("set_aside", "path, size, mtime", snapshot.2)] {
                    for row in rows {
                        try db.execute(sql: """
                            INSERT INTO \(table) (\(names.joined(separator: ", ")))
                            VALUES (\(databaseQuestionMarks(count: names.count)))
                            ON CONFLICT(\(conflict)) DO UPDATE SET
                            \(names.map { "\($0) = excluded.\($0)" }.joined(separator: ", "))
                            WHERE excluded.updated_at >= \(table).updated_at
                            """, arguments: StatementArguments(names.map { row[$0] as DatabaseValue }))
                    }
                }
                for row in snapshot.1 {
                    try db.execute(sql: """
                        INSERT INTO header_cache (path,mtime,captured,width,height) VALUES (?,?,?,?,?)
                        ON CONFLICT(path) DO UPDATE SET mtime=excluded.mtime,captured=excluded.captured,
                        width=excluded.width,height=excluded.height WHERE excluded.mtime >= header_cache.mtime
                        """, arguments: [row["path"] as String, row["mtime"] as Double,
                                            row["captured"] as Double?, row["width"] as Int?, row["height"] as Int?])
                }
            }
            writer = recovered
            status.withLock { $0 = MetadataPersistenceStatus(isPersistent: true, primaryURL: primary, errorDescription: nil) }
            return MetadataRecoveryResult(metadataCount: snapshot.0.count)
        } catch {
            status.withLock { $0 = MetadataPersistenceStatus(isPersistent: false, primaryURL: primary,
                                                            errorDescription: error.localizedDescription) }
            throw error
        }
    }

    // MARK: - Batched reads (grid)

    /// Rating and flag for every file URL in `urls`, in one DB round trip
    /// per 500 URLs. URLs without a row fall back to the file's xattrs,
    /// then to `FileRecord()` (0 stars, not flagged). Non-file URLs are
    /// left out. Never throws: a DB error reads as "no rows".
    public func records(for urls: [URL]) async -> [URL: FileRecord] {
        (try? await recordsStrict(for: urls)) ?? Self.attributeRecords(for: urls)
    }

    /// A guaranteed database snapshot for Undo baselines. A missing row
    /// imports valid file attributes as usual; a failed query throws instead
    /// of inventing a default record. Non-file URLs are left out.
    public func recordsStrict(for urls: [URL]) async throws -> [URL: FileRecord] {
        let fileURLs = urls.filter(\.isFileURL)
        var byKey: [String: [URL]] = [:]
        byKey.reserveCapacity(fileURLs.count)
        for (url, key) in zip(fileURLs, CanonicalPath.keys(fileURLs)) {
            byKey[key, default: []].append(url)
        }
        let found = try await currentRows(byKey.map { Place(key: $0.key, url: $0.value[0]) })

        var result: [URL: FileRecord] = [:]
        result.reserveCapacity(urls.count)
        for (key, group) in byKey {
            for url in group {
                result[url] = found[key]?.record ?? FileAttributes.record(at: url)
            }
        }
        return result
    }

    private static func attributeRecords(for urls: [URL]) -> [URL: FileRecord] {
        var records: [URL: FileRecord] = [:]
        for url in urls where url.isFileURL {
            records[url] = FileAttributes.record(at: url)
        }
        return records
    }

    // MARK: - Header cache (sorting)

    /// Cached header values for `files` (URL → its current modification
    /// date). A row counts only when it was read at that same date, so an
    /// edited file is read again. One DB round trip per 500 files; missing
    /// or stale entries are left out. Never throws.
    public func cachedHeaders(for files: [URL: Date]) async -> [URL: ImageHeaderInfo] {
        var byKey: [String: [(URL, Double)]] = [:]
        let urls = files.keys.filter(\.isFileURL)
        for (url, key) in zip(urls, CanonicalPath.keys(urls)) {
            byKey[key, default: []].append((url, files[url]!.timeIntervalSince1970))
        }
        let keys = Array(byKey.keys)
        let rows: [String: (Double, ImageHeaderInfo)] = (try? await readOnlyAccess { db in
            var out: [String: (Double, ImageHeaderInfo)] = [:]
            var start = 0
            while start < keys.count {
                let chunk = Array(keys[start..<min(start + Self.batchChunk, keys.count)])
                start += Self.batchChunk
                let cursor = try Row.fetchCursor(
                    db, sql: """
                        SELECT path, mtime, captured, width, height FROM header_cache
                        WHERE path IN (\(databaseQuestionMarks(count: chunk.count)))
                        """,
                    arguments: StatementArguments(chunk))
                while let row = try cursor.next() {
                    let captured: Double? = row["captured"]
                    out[row["path"]] = (row["mtime"], ImageHeaderInfo(
                        dateCaptured: captured.map { Date(timeIntervalSince1970: $0) },
                        pixelWidth: row["width"], pixelHeight: row["height"]))
                }
            }
            return out
        }) ?? [:]
        var result: [URL: ImageHeaderInfo] = [:]
        for (key, entries) in byKey {
            guard let (mtime, info) = rows[key] else { continue }
            for (url, wanted) in entries where abs(wanted - mtime) < 0.000_001 {
                result[url] = info
            }
        }
        return result
    }

    /// Stores header values read at each file's modification date (one
    /// transaction). Never throws: it is a cache.
    public func storeHeaders(_ headers: [URL: (modified: Date, info: ImageHeaderInfo)]) async {
        let urls = headers.keys.filter(\.isFileURL)
        guard !urls.isEmpty else { return }
        let rows = zip(urls, CanonicalPath.keys(urls)).map { url, key in
            (key, headers[url]!.modified.timeIntervalSince1970, headers[url]!.info)
        }
        // Callers that store a few rows at a time would never reach the size
        // below, so the first store of a launch trims too.
        let first = !headersPruned
        headersPruned = true
        try? await writer.write { db in
            for (key, mtime, info) in rows {
                try db.execute(sql: """
                    INSERT OR REPLACE INTO header_cache (path, mtime, captured, width, height)
                    VALUES (?, ?, ?, ?, ?)
                    """,
                    arguments: [key, mtime, info.dateCaptured?.timeIntervalSince1970,
                                info.pixelWidth, info.pixelHeight])
            }
            // A big scan is the moment the table can have grown: keep it bounded.
            if first || rows.count >= 100 { try Self.pruneHeaderCache(db, keeping: Self.maxHeaderRows) }
        }
    }

    /// Most rows `header_cache` keeps (about 100 bytes each, so ~10 MB).
    /// The oldest written go first.
    nonisolated(unsafe) static var maxHeaderRows = 100_000

    static func pruneHeaderCache(_ db: Database, keeping limit: Int) throws {
        let count = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM header_cache") ?? 0
        guard count > limit else { return }
        try db.execute(sql: """
            DELETE FROM header_cache WHERE rowid IN
              (SELECT rowid FROM header_cache ORDER BY rowid LIMIT ?)
            """, arguments: [count - limit])
    }

#if DEBUG
    /// Test seam: rows currently in `header_cache` / `recent_folders`.
    func tableCountsForTesting() async throws -> (headers: Int, recents: Int) {
        try await readOnlyAccess { db in
            (try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM header_cache") ?? 0,
             try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM recent_folders") ?? 0)
        }
    }
#endif

    // MARK: - Ratings

    public func rating(for url: URL) async throws -> Int {
        try await fileRecord(for: url).rating
    }

    public func setRating(_ rating: Int, for url: URL) async throws {
        try await setRating(rating, for: [url])
    }

    /// Set the same rating (clamped to 0…5) on every URL in one transaction.
    public func setRating(_ stars: Int, for urls: [URL]) async throws {
        let clamped = max(0, min(5, stars))
        let rows = try urls.map { try metadataRow(for: $0, rating: clamped) }
        guard !rows.isEmpty else { return }
        try await write(rows) { db in
            for row in rows { try Self.upsertRow(row, in: db) }
        }
        await mirror(rows)
    }

    // MARK: - Flag

    public func isFlagged(_ url: URL) async throws -> Bool {
        try await fileRecord(for: url).flagged
    }

    private func fileRecord(for url: URL) async throws -> FileRecord {
        let key = try Self.key(for: url)
        return try await currentRows([Place(key: key, url: url)])[key]?.record ?? FileAttributes.record(at: url)
    }

    public func setFlag(_ flag: Bool, for url: URL) async throws {
        try await setFlag(flag, for: [url])
    }

    /// Set the same flag on every URL in one transaction.
    public func setFlag(_ flagged: Bool, for urls: [URL]) async throws {
        let rows = try urls.map { try metadataRow(for: $0, flagged: flagged) }
        guard !rows.isEmpty else { return }
        try await write(rows) { db in
            for row in rows { try Self.upsertRow(row, in: db) }
        }
        await mirror(rows)
    }

    /// Set or restore mixed ratings in one transaction, preserving flags.
    @discardableResult
    public func setRatings(_ values: [URL: Int]) async throws -> MetadataWriteResult {
        let rows = try values.map { try metadataRow(for: $0.key, rating: max(0, min(5, $0.value))) }
        return try await writeFieldRows(rows)
    }

    /// Set or restore mixed flags in one transaction, preserving ratings.
    @discardableResult
    public func setFlags(_ values: [URL: Bool]) async throws -> MetadataWriteResult {
        let rows = try values.map { try metadataRow(for: $0.key, flagged: $0.value) }
        return try await writeFieldRows(rows)
    }

    private func writeFieldRows(_ rows: [MetaRow]) async throws -> MetadataWriteResult {
        // Aliases of the same canonical file must agree, regardless of
        // dictionary iteration order. Validate before starting any writes.
        var byPath: [String: MetaRow] = [:]
        for row in rows {
            if let prior = byPath[row.path],
               prior.rating != row.rating || prior.flagged != row.flagged {
                throw MetadataStoreError.conflictingValuesForCanonicalPath
            }
            byPath[row.path] = row
        }
        guard !rows.isEmpty else { return MetadataWriteResult(previous: [:], new: [:]) }
        let uniqueRows = byPath.values.coldSorted { $0.path < $1.path }
        let result = try await write(rows) { db in
            var previous: [URL: FileRecord] = [:]
            for row in rows { previous[row.url] = try Self.record(for: row, in: db) }
            for row in uniqueRows { try Self.upsertRow(row, in: db) }
            var new: [URL: FileRecord] = [:]
            for row in rows { new[row.url] = try Self.record(for: row, in: db) }
            return MetadataWriteResult(previous: previous, new: new)
        }
        await mirror(rows)
        return result
    }

    // MARK: - Tags (Finder)

    /// The file's Finder tag names, sorted. Kept for existing callers;
    /// new code should use `FinderTags` (ShrikeIO), which also has colours.
    public func tags(for url: URL) async throws -> [String] {
        guard url.isFileURL else { throw MetadataStoreError.urlNotFileScheme }
        let values = try? url.resourceValues(forKeys: [.tagNamesKey])
        return (values?.tagNames ?? []).coldSorted()
    }

    // MARK: - Identity changes

    /// Copy or move `source`'s record to `destination` (FileOps).
    /// `.move` = `rekey`, `.copy` = `copyMetadata`.
    public func transfer(from source: URL, to destination: URL, mode: TransferMode) async throws {
        switch mode {
        case .move: try await rekey(from: source, to: destination)
        case .copy: try await copyMetadata(from: source, to: destination)
        }
    }

    /// The file at `old` now lives at `new` (rename, move, trash, untrash,
    /// in-place overwrite when `old == new`). Moves the rating and flag. When
    /// the file brings none, a row already at `new` stays unless it provably is
    /// about another photo: after a rename that was cut off it is this photo's
    /// own. Re-stamps the xattrs on `new` so they match the DB.
    public func rekey(from old: URL, to new: URL) async throws {
        let oldKey = try Self.key(for: old)
        let newKey = try Self.key(for: new)
        endReplacing(oldKey)
        // Until the new photo has its row, reads must not touch the ones of the old photo.
        let replaced = replacing.contains(newKey)
        defer { endReplacing(newKey) }
        // The row at `old` too is compared with the file, which is at `new` by now.
        var places = [Place(key: newKey, url: new, arriving: true)]
        if oldKey != newKey { places.append(Place(key: oldKey, url: new)) }
        _ = try await currentRows(places)
        let file = FileNow(new)
        let note = announced.removeValue(forKey: newKey)
        let values: FileRecord? = try await writer.write { db in
            try Self.end(note, newKey, in: db)
            if replaced { try Self.setAside(newKey, in: db) }
            if oldKey != newKey, try Self.stored(oldKey, in: db) != nil {
                try Self.setAside(newKey, in: db)
                try db.execute(sql: "UPDATE file_metadata SET path = ? WHERE path = ?",
                               arguments: [newKey, oldKey])
            }
            guard let row = try Self.stored(newKey, in: db) else {
                // A row of its own keeps it apart from the photo it replaced.
                if file != nil, try Self.hasSetAside(newKey, in: db) {
                    try Self.insert(newKey, FileAttributes.record(at: new), file: file, in: db)
                }
                return nil
            }
            try Self.stamp(newKey, file, in: db)
            return row.record
        }
        addProof([Place(key: newKey, url: new)])
        guard let values else { return }
        if writeFileAttributes() {
            FileAttributes.setRating(values.rating, at: new)
            FileAttributes.setFlag(values.flagged, at: new)
        }
    }

    /// `destination` is a copy of `source` that was just written (Copy, Save
    /// As): give it the same rating and flag, or none when `source` has none.
    /// `source` keeps its own; a row already at `destination` was about the
    /// photo that sat there before and is set aside.
    public func copyMetadata(from source: URL, to destination: URL) async throws {
        let srcKey = try Self.key(for: source)
        let dstKey = try Self.key(for: destination)
        guard srcKey != dstKey else { return }
        defer { endReplacing(dstKey) }      // only when the copy has its row
        let values = try await currentRows([Place(key: srcKey, url: source)])[srcKey]?.record
            ?? FileAttributes.record(at: source)
        let file = FileNow(destination)
        guard file != nil || values != FileRecord() else { return }
        // A save can keep the replaced file's attributes: without a row they
        // would bring its rating back.
        let carried = FileAttributes.record(at: destination)
        let note = announced.removeValue(forKey: dstKey)
        let stored = try await writer.write { db in
            try Self.end(note, dstKey, in: db)
            try Self.setAside(dstKey, in: db)
            guard try values != FileRecord() || carried != values || Self.hasSetAside(dstKey, in: db) else { return false }
            try Self.insert(dstKey, values, file: file, in: db)
            return true
        }
        guard stored else { return }
        addProof([Place(key: dstKey, url: destination)])
        guard writeFileAttributes() else { return }
        if values != FileRecord() {
            FileAttributes.setRating(values.rating, at: destination)
            FileAttributes.setFlag(values.flagged, at: destination)
        } else {
            FileAttributes.mirror(from: source, to: destination)
        }
    }

    // MARK: - Private helpers

    static func key(for url: URL) throws -> String {
        guard url.isFileURL else { throw MetadataStoreError.urlNotFileScheme }
        return CanonicalPath.key(url)
    }

    private struct MetaRow: Sendable {
        let path: String
        /// The file as the caller spelled it (for the xattr seed).
        let url: URL
        let rating: Int?
        let flagged: Bool?
    }

    private func metadataRow(
        for url: URL, rating: Int? = nil, flagged: Bool? = nil
    ) throws -> MetaRow {
        MetaRow(path: try Self.key(for: url), url: url, rating: rating, flagged: flagged)
    }

    /// Looks which rows are about the files now, then runs `body` in one
    /// transaction. No file is opened inside it.
    private func write<T: Sendable>(
        _ rows: [MetaRow], _ body: @escaping @Sendable (Database) throws -> T
    ) async throws -> T {
        for row in rows where replacing.contains(row.path) || noting.contains(row.path) {
            let before = ratedMeanwhile[row.path]
            ratedMeanwhile[row.path] = (row.rating ?? before?.rating, row.flagged ?? before?.flagged)
        }
        let places = rows.map { Place(key: $0.path, url: $0.url) }
        _ = try await currentRows(places)
        let (result, unproven) = try await writer.write { db in
            let result = try body(db)
            return (result, try Self.unproven(places, in: db))
        }
        addProof(unproven)
        return result
    }

    /// Writes what the store says into the files, away from the store: on a network disk each file takes a while, and
    /// everybody who asks for a rating would wait for all of them.
    ///
    /// So a photo can be rated again, renamed, replaced or saved meanwhile. A value goes only into the file it is
    /// about, not into another photo that has the name by now, and afterwards the store is asked again:
    /// whoever writes last into a file leaves the newest value there.
    private func mirror(_ rows: [MetaRow]) async {
        guard writeFileAttributes() else { return }
        let places = rows.map { Place(key: $0.path, url: $0.url) }
        var before: [String: StoredRecord] = [:]
        for _ in 0..<4 {                                           // somebody who never stops rating
            guard let now = try? await currentRows(places), await Self.write(now, ifNot: before, rows) else { return }
            before = now
        }
    }

    /// False: they all have it.
    private nonisolated static func write(_ now: [String: StoredRecord], ifNot before: [String: StoredRecord], _ rows: [MetaRow]) async -> Bool {
        var isNew = false
        for row in rows {
            guard let stored = now[row.path], before[row.path]?.record != stored.record else { continue }
            isNew = true
            for _ in 0..<2 {                                       // saved between the look and the write
                guard let file = FileNow(row.url), stored.describes(file) || stored.isSaved(as: file),
                      !FileAttributes.set(stored.record, on: file, rating: row.rating != nil, flag: row.flagged != nil) else { break }
            }
        }
        return isNew
    }

    static func stored(_ key: String, in db: Database) throws -> StoredRecord? {
        try Row.fetchOne(db.cachedStatement(sql: "SELECT \(StoredRecord.columns) FROM file_metadata WHERE path = ?"),
                         arguments: [key]).map { StoredRecord($0) }
    }

    private static func unproven(_ places: [Place], in db: Database) throws -> [Place] {
        var keys = Set<String>()
        for start in stride(from: 0, to: places.count, by: batchChunk) {
            let chunk = places[start..<min(start + batchChunk, places.count)].map(\.key)
            keys.formUnion(try String.fetchAll(db, sql: """
                SELECT path FROM file_metadata WHERE path IN (\(databaseQuestionMarks(count: chunk.count)))
                AND (proof_mtime IS NULL OR proof_mtime <> mtime)
                """, arguments: StatementArguments(chunk)))
        }
        return places.filter { keys.contains($0.key) }
    }

    private static func upsertRow(_ row: MetaRow, in db: Database) throws {
        let file = FileNow(row.url)
        if try stamp(row.path, file, rating: row.rating, flagged: row.flagged, in: db) { return }
        // Seed from xattrs (file moved in from Finder / another Mac).
        let seed = FileAttributes.record(at: row.url)
        try insert(row.path, FileRecord(rating: row.rating ?? seed.rating, flagged: row.flagged ?? seed.flagged),
                   file: file, in: db)
    }

    /// Gives an existing row the file's size and dates of now, and the values
    /// that are not nil. False when there is no row. The proof counts only for
    /// the date it was read at, so a changed file makes it void by itself.
    @discardableResult
    private static func stamp(_ key: String, _ file: FileNow?, rating: Int? = nil, flagged: Bool? = nil,
                              in db: Database) throws -> Bool {
        try db.cachedStatement(sql: """
            UPDATE file_metadata SET size = COALESCE(?, size), mtime = COALESCE(?, mtime),
              created = COALESCE(?, created), updated_at = ?, rating = COALESCE(?, rating),
              flagged = COALESCE(?, flagged) WHERE path = ?
            """).execute(arguments: [file?.size, file?.mtime, file?.created, Date().timeIntervalSince1970,
                                     rating, flagged.map { $0 ? 1 : 0 }, key])
        return db.changesCount > 0
    }

    private static func record(for row: MetaRow, in db: Database) throws -> FileRecord {
        try stored(row.path, in: db)?.record ?? FileAttributes.record(at: row.url)
    }

    // MARK: - Migrations

    private static func runMigrations(on writer: DatabaseQueue) throws {
        var migrator = DatabaseMigrator()
        migrator.registerMigration("v1") { db in
            try db.execute(sql: """
                CREATE TABLE file_metadata (
                    content_hash TEXT PRIMARY KEY,
                    path TEXT NOT NULL,
                    size INTEGER NOT NULL,
                    mtime REAL NOT NULL,
                    rating INTEGER NOT NULL DEFAULT 0,
                    flagged INTEGER NOT NULL DEFAULT 0,
                    updated_at REAL NOT NULL
                )
            """)
            try db.execute(sql: """
                CREATE TABLE file_tags (
                    content_hash TEXT NOT NULL,
                    tag TEXT NOT NULL,
                    PRIMARY KEY (content_hash, tag),
                    FOREIGN KEY (content_hash) REFERENCES file_metadata(content_hash) ON DELETE CASCADE
                )
            """)
            try db.execute(sql: "CREATE INDEX idx_metadata_rating ON file_metadata(rating)")
            try db.execute(sql: "CREATE INDEX idx_metadata_flagged ON file_metadata(flagged)")
            try db.execute(sql: """
                CREATE TABLE recent_folders (
                    path TEXT PRIMARY KEY,
                    last_opened REAL NOT NULL
                )
            """)
        }
        // v2: key user metadata by canonical path, not
        // SHA256(path ‖ mtime ‖ size). Several v1 rows can collapse onto
        // one path (the file was re-saved); the newest non-zero rating /
        // flag wins and tags are unioned.
        migrator.registerMigration("v2-path-key") { db in
            // Read everything first, drop the old tables (child first),
            // then create the new ones under their final names. No
            // ALTER TABLE RENAME: GRDB migrations run with legacy rename
            // semantics, which would leave foreign keys pointing at the
            // temporary name.
            let rows = try Row.fetchAll(db, sql: """
                SELECT content_hash, path, size, mtime, rating, flagged, updated_at
                FROM file_metadata ORDER BY updated_at ASC
                """)
            let tagRows = try Row.fetchAll(db, sql: "SELECT content_hash, tag FROM file_tags")
            try db.execute(sql: "DROP TABLE file_tags")
            try db.execute(sql: "DROP TABLE file_metadata")
            try db.execute(sql: """
                CREATE TABLE file_metadata (
                    path TEXT PRIMARY KEY NOT NULL,
                    size INTEGER NOT NULL DEFAULT 0,
                    mtime REAL NOT NULL DEFAULT 0,
                    rating INTEGER NOT NULL DEFAULT 0,
                    flagged INTEGER NOT NULL DEFAULT 0,
                    updated_at REAL NOT NULL
                )
            """)
            try db.execute(sql: """
                CREATE TABLE file_tags (
                    path TEXT NOT NULL,
                    tag TEXT NOT NULL,
                    PRIMARY KEY (path, tag),
                    FOREIGN KEY (path) REFERENCES file_metadata(path)
                        ON DELETE CASCADE ON UPDATE CASCADE
                )
            """)
            try db.execute(sql: "CREATE INDEX idx_metadata_rating ON file_metadata(rating)")
            try db.execute(sql: "CREATE INDEX idx_metadata_flagged ON file_metadata(flagged)")

            var hashToPath: [String: String] = [:]
            for r in rows {
                let hash: String = r["content_hash"]
                let rawPath: String = r["path"]
                let path = CanonicalPath.of(URL(fileURLWithPath: rawPath))
                hashToPath[hash] = path
                try Self.mergeRow(path: path, from: r, in: db)
            }
            for t in tagRows {
                let hash: String = t["content_hash"]
                guard let path = hashToPath[hash] else { continue }
                try db.execute(sql: "INSERT OR IGNORE INTO file_tags (path, tag) VALUES (?, ?)",
                               arguments: [path, t["tag"] as String])
            }
        }
        // v3: tags are Finder tags on the file. No app code
        // ever wrote `file_tags` (only tests), so nothing is carried over.
        migrator.registerMigration("v3-drop-file-tags") { db in
            try db.execute(sql: "DROP TABLE IF EXISTS file_tags")
        }
        // v4: keys on case-insensitive volumes become case-folded
        // (`CanonicalPath.key`). Rows that now collide merge: newest
        // non-zero rating / flag wins.
        migrator.registerMigration("v4-case-insensitive-keys") { db in
            let rows = try Row.fetchAll(db, sql: """
                SELECT path, size, mtime, rating, flagged, updated_at
                FROM file_metadata ORDER BY updated_at ASC
                """)
            for r in rows {
                let old: String = r["path"]
                let new = CanonicalPath.key(URL(fileURLWithPath: old))
                guard new != old else { continue }
                try db.execute(sql: "DELETE FROM file_metadata WHERE path = ?", arguments: [old])
                try Self.mergeRow(path: new, from: r, in: db)
            }
        }
        // v5: header values for sorting, keyed by
        // canonical path; a row is valid only for the mtime it was read at.
        migrator.registerMigration("v5-header-cache") { db in
            try db.execute(sql: """
                CREATE TABLE header_cache (
                    path TEXT PRIMARY KEY NOT NULL,
                    mtime REAL NOT NULL,
                    captured REAL,
                    width INTEGER,
                    height INTEGER
                )
            """)
        }
        // v6: what tells another photo at the same path apart (SameFile.swift),
        // and the rows that made room (SetAside.swift). Old rows keep NULL and
        // are taken for the photo that is there.
        migrator.registerMigration("v6-capture-time") { db in
            try db.execute(sql: "ALTER TABLE file_metadata ADD COLUMN created REAL")
            try db.execute(sql: "ALTER TABLE file_metadata ADD COLUMN captured TEXT")
            try db.execute(sql: "ALTER TABLE file_metadata ADD COLUMN exposure TEXT")
            try db.execute(sql: "ALTER TABLE file_metadata ADD COLUMN proof_mtime REAL")
            try db.execute(sql: """
                CREATE TABLE set_aside (
                    path TEXT NOT NULL,
                    size INTEGER NOT NULL,
                    mtime REAL NOT NULL,
                    rating INTEGER NOT NULL,
                    flagged INTEGER NOT NULL,
                    updated_at REAL NOT NULL,
                    created REAL,
                    captured TEXT,
                    exposure TEXT,
                    proof_mtime REAL,
                    seen_size REAL,
                    seen_mtime REAL,
                    PRIMARY KEY (path, size, mtime)
                )
            """)
        }
        // v7: nothing reads the recent-folders history (the menus use AppKit's),
        // and "Clear Menu" never reached it. The table stays, empty.
        migrator.registerMigration("v7-clear-recent-folders") { db in
            try db.execute(sql: "DELETE FROM recent_folders")
        }
        try migrator.migrate(writer)
    }

    /// Insert `r` under `path`; on conflict later rows overwrite, except a
    /// zero never overwrites a non-zero rating / flag. Callers feed rows
    /// oldest first.
    private static func mergeRow(path: String, from r: Row, in db: Database) throws {
        try db.execute(sql: """
            INSERT INTO file_metadata (path, size, mtime, rating, flagged, updated_at)
            VALUES (?, ?, ?, ?, ?, ?)
            ON CONFLICT(path) DO UPDATE SET
              size = excluded.size,
              mtime = excluded.mtime,
              updated_at = excluded.updated_at,
              rating = CASE WHEN excluded.rating != 0 THEN excluded.rating ELSE rating END,
              flagged = CASE WHEN excluded.flagged != 0 THEN excluded.flagged ELSE flagged END
            """,
            arguments: [path, r["size"] as Int64, r["mtime"] as Double,
                        r["rating"] as Int, r["flagged"] as Int, r["updated_at"] as Double])
    }
}

// MARK: - Read access

extension MetadataStore {
    /// Runs `body` read-only inside a deferred transaction on the store's
    /// queue: what GRDB's async `read` does, minus its crash.
    ///
    /// Why not `writer.read { }` (async): in GRDB 6.29.3 (unchanged in
    /// 7.11.1) `DatabaseQueue.asyncRead` calls `endReadOnly()` from a
    /// `defer` even when `beginReadOnly()` threw. `PRAGMA query_only = 1`
    /// throws SQLITE_IOERR once the database file or its folder is removed
    /// while the store is open (a test's tearDown deleting its temp folder;
    /// a user deleting Application Support). The read-only depth then drops
    /// to -1: debug builds trap with "unbalanced endReadOnly()"
    /// (GRDB/Core/Database.swift:770), release builds silently drop the
    /// read-only guard for the rest of the connection's life.
    /// `Database.readOnly` balances itself, so here the error is thrown
    /// to the caller like any other read error.
    ///
    /// Like GRDB 6's async calls, this does not observe Task cancellation:
    /// a started read always finishes.
    ///
    /// Lives in an extension on purpose: extension methods are called
    /// directly, so adding this did not shift the actor's method table.
    /// (Inside the actor body it moved every later method one slot down,
    /// and dependents that an incremental build did not recompile called
    /// `rating(for:)` when they meant `setRating(_:for:)`.)
    func readOnlyAccess<T: Sendable>(
        _ body: @escaping @Sendable (Database) throws -> T
    ) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            writer.asyncUnsafeRead { dbResult in
                continuation.resume(with: dbResult.flatMap { db in
                    Result {
                        try db.readOnly {
                            var value: T?
                            try db.inTransaction(.deferred) {
                                value = try body(db)
                                return .commit
                            }
                            guard let value else {
                                throw DatabaseError(resultCode: .SQLITE_ERROR,
                                                    message: "read finished without a value")
                            }
                            return value
                        }
                    }
                })
            }
        }
    }
}

// MARK: - Extended attributes

/// Rating / flag mirrored on the file itself. Failures (read-only volume,
/// FAT32 without xattr support) are ignored — the DB stays the source of
/// truth for files Shrike knows.
public enum FileAttributes {
    public static let ratingName = "app.shrike.rating"
    public static let flagName = "app.shrike.flag"

    public static func rating(at url: URL) -> Int? {
        guard let s = read(ratingName, at: url), let v = Int(s), (0...5).contains(v) else { return nil }
        return v
    }

    public static func flag(at url: URL) -> Bool? {
        guard let s = read(flagName, at: url) else { return nil }
        return s == "1"
    }

    #if DEBUG
    /// Test seam: called before each write into a file.
    static let beforeWriteForTesting = OSAllocatedUnfairLock<(@Sendable (URL) -> Void)?>(initialState: nil)
    #endif

    /// What the file says about itself; 0 stars and no flag when nothing.
    static func record(at url: URL) -> FileRecord {
        FileRecord(rating: rating(at: url) ?? 0, flagged: flag(at: url) ?? false)
    }

    public static func setRating(_ rating: Int, at url: URL) {
        write(String(max(0, min(5, rating))), name: ratingName, at: url)
    }

    public static func setFlag(_ flag: Bool, at url: URL) {
        write(flag ? "1" : "0", name: flagName, at: url)
    }

    /// Writes them to `file`, and to nothing else that may be at its path by now. False: it is not there any more.
    @discardableResult
    static func set(_ record: FileRecord, on file: FileNow, rating: Bool = true, flag: Bool = true) -> Bool {
        #if DEBUG
        beforeWriteForTesting.withLock { $0 }?(file.url)
        #endif
        guard !file.isRemote else {              // only in iCloud: opening it could download it
            guard let now = FileNow(file.url), now.size == file.size, now.mtime == file.mtime,
                  now.created == file.created else { return false }
            if rating { setRating(record.rating, at: file.url) }
            if flag { setFlag(record.flagged, at: file.url) }
            return true
        }
        let fd = file.url.withUnsafeFileSystemRepresentation { path in path.map { open($0, O_RDONLY | O_NONBLOCK) } ?? -1 }
        guard fd >= 0 else { return false }
        defer { close(fd) }
        var now = stat()
        guard fstat(fd, &now) == 0, Int64(now.st_size) == file.size,
              Double(now.st_mtimespec.tv_sec) + Double(now.st_mtimespec.tv_nsec) / 1e9 == file.mtime,
              Double(now.st_birthtimespec.tv_sec) + Double(now.st_birthtimespec.tv_nsec) / 1e9 == file.created else { return false }
        for (name, value) in [(ratingName, rating ? String(max(0, min(5, record.rating))) : nil), (flagName, flag ? record.flagged ? "1" : "0" : nil)] {
            guard let value else { continue }
            let bytes = Array(value.utf8)
            _ = fsetxattr(fd, name, bytes, bytes.count, 0, 0)
        }
        return true
    }

    /// Makes `destination` carry exactly the rating and flag attributes of `source`.
    static func mirror(from source: URL, to destination: URL) {
        for name in [ratingName, flagName] {
            if let value = read(name, at: source) {
                write(value, name: name, at: destination)
            } else {
                destination.withUnsafeFileSystemRepresentation { path in
                    if let path { _ = removexattr(path, name, 0) }
                }
            }
        }
    }

    static func read(_ name: String, at url: URL) -> String? {
        url.withUnsafeFileSystemRepresentation { path -> String? in
            guard let path else { return nil }
            let size = getxattr(path, name, nil, 0, 0, 0)
            guard size > 0, size < 64 else { return nil }
            var buf = [UInt8](repeating: 0, count: size)
            let got = getxattr(path, name, &buf, size, 0, 0)
            guard got == size else { return nil }
            return String(decoding: buf, as: UTF8.self)
        }
    }

    @discardableResult
    static func write(_ value: String, name: String, at url: URL) -> Bool {
        #if DEBUG
        beforeWriteForTesting.withLock { $0 }?(url)
        #endif
        return url.withUnsafeFileSystemRepresentation { path -> Bool in
            guard let path else { return false }
            let bytes = Array(value.utf8)
            return setxattr(path, name, bytes, bytes.count, 0, 0) == 0
        }
    }
}

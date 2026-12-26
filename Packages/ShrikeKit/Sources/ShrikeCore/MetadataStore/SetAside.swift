//
//  SetAside.swift
//  ShrikeCore
//
//  Ratings of photos that are not at their path now. A row that has to make
//  room (Replace, another photo under a reused name) moves to `set_aside` with
//  the size and date of its photo; it is never deleted. When that photo is at
//  the path again (Undo, Redo, the old card) its row comes back.
//
//  Undo only puts bytes back and does not tell this store, so every read and
//  every write looks first. The usual look costs one `stat` per rated photo.
//

import Foundation
import GRDB
import os

extension MetadataStore {
    /// A row's key and the file it may be about.
    struct Place: Sendable {
        let key: String
        let url: URL
        /// The file was just moved here. It can be another version of the photo it
        /// replaced, so the same capture time does not bring that one's row back.
        var arriving = false
    }

    private enum Verdict: Sendable {
        /// The set-aside row is about this file.
        case back(StoredRecord, FileNow)
        /// The live row is about another photo.
        case other(FileNow)
        /// Looked inside the file and found no proof: do not look again.
        case same(FileNow, CameraFacts)
    }

    private struct Finding: Sendable {
        let place: Place
        let live: StoredRecord?
        let verdict: Verdict

        var record: StoredRecord? {
            switch verdict {
            case .back(let row, _): row
            case .other: nil
            case .same: live
            }
        }

        /// The capture time of the row that comes back, if it has proof.
        var comesBack: String? {
            if case .back(let row, _) = verdict, row.hasProof { row.camera.captured } else { nil }
        }
    }

    // MARK: - Looking

    /// The row that is about the file at each place now. The answer does not
    /// depend on the write that remembers it, so a failed write changes nothing.
    func currentRows(_ places: [Place]) async throws -> [String: StoredRecord] {
        let keys = Array(Set(places.map(\.key)))
        let (live, aside, seen) = try await readOnlyAccess { db in
            var live: [String: StoredRecord] = [:]
            var aside: [String: [StoredRecord]] = [:]
            var seen: [String: [Double]] = [:]
            live.reserveCapacity(keys.count)
            for start in stride(from: 0, to: keys.count, by: Self.batchChunk) {
                let chunk = Array(keys[start..<min(start + Self.batchChunk, keys.count)])
                let marks = databaseQuestionMarks(count: chunk.count)
                let rows = try Row.fetchCursor(
                    db, sql: "SELECT \(StoredRecord.columns) FROM file_metadata WHERE path IN (\(marks))",
                    arguments: StatementArguments(chunk))
                while let row = try rows.next() {
                    let record = StoredRecord(row)
                    live[record.path] = record
                }
                let away = try Row.fetchCursor(
                    db, sql: """
                        SELECT \(StoredRecord.columns), updated_at, seen_size, seen_mtime FROM set_aside
                        WHERE path IN (\(marks)) ORDER BY updated_at DESC
                        """, arguments: StatementArguments(chunk))
                while let row = try away.next() {
                    aside[row["path"], default: []].append(StoredRecord(row, updatedAt: row["updated_at"]))
                    seen[row["path"]] = [row["seen_size"] as Double? ?? -1, row["seen_mtime"] as Double? ?? -1]
                }
            }
            return (live, aside, seen)
        }
        // Nothing to compare: no look at the file at all.
        let doubtful = places.filter { aside[$0.key] != nil || live[$0.key]?.hasProof == true }
        guard !doubtful.isEmpty else { return live }
        func look(_ places: [Place], _ others: [String: [StoredRecord]] = [:]) async -> [Finding] {
            await HeaderLanes.reading(places.count).map(places) { place in
                Self.judge(place, live: live[place.key], aside: aside[place.key] ?? [], seen: seen[place.key], others)
            }.compactMap { $0 }
        }
        var findings = await look(doubtful)
        guard !findings.isEmpty else { return live }
        let times = findings.compactMap(\.comesBack)
        if !times.isEmpty {
            let others = try await rows(captured: times)
            var sure: [Finding] = [], again: [Place] = []       // where another name has a row of such a photo
            for finding in findings {
                let rows = finding.comesBack.flatMap { others[$0] } ?? []
                if rows.contains(where: { $0.path != finding.place.key }) { again.append(finding.place) } else { sure.append(finding) }
            }
            findings = await sure + look(again, others)
        }
        try? await remember(findings)
        var out = live
        for finding in findings { out[finding.place.key] = finding.record }
        return out
    }

    /// Nil when the live row (or none) stands and there is nothing to remember.
    private static func judge(_ place: Place, live: StoredRecord?, aside: [StoredRecord],
                              seen: [Double]?, _ others: [String: [StoredRecord]]) -> Finding? {
        guard let file = FileNow(place.url) else { return nil }
        // A note is about one very photo that may never have arrived: another one with its size and date is not it.
        let aside = aside.filter { !$0.isNote || $0.isCreated(with: file) }
        func found(_ verdict: Verdict) -> Finding { Finding(place: place, live: live, verdict: verdict) }
        func back(_ row: StoredRecord) -> Finding {
            let others = row.hasProof ? row.camera.captured.flatMap { others[$0] } : nil
            return found(.back(others.map { withNewerStars(row, file, $0) } ?? row, file))
        }
        // Several rows can fit: photos of one size and date had this name one after the other. The creation
        // date tells them apart; without one that fits, the live row stands, then the newest.
        let twin = aside.first { $0.describes(file, slack: 2) && $0.isCreated(with: file) }
        for slack in [0.001, 2.0] {
            if let live, live.describes(file, slack: slack) {
                guard let twin, live.created != nil, !live.isCreated(with: file) else { return nil }
                return back(twin)
            }
            if let row = aside.first(where: { $0.describes(file, slack: slack) }) { return back(twin ?? row) }
        }
        let suspect = live?.mayBeOther(than: file) ?? false
        let seenThis = seen.map { $0[0] == Double(file.size) && abs($0[1] - file.mtime) < 0.001 } ?? false
        let known = seenThis || place.arriving ? [] : aside.filter { $0.hasProof && $0.camera.captured != nil }
        guard suspect || (!known.isEmpty && (live == nil || live?.hasProof == true)),
              let now = file.readCamera() else { return nil }
        // Edited elsewhere while its row was aside: size and date moved on, the
        // capture time is still its own (and not the live row's).
        if now.captured != nil, now.captured != live?.camera.captured,
           let row = known.first(where: { $0.camera.captured == now.captured && !$0.camera.exposureDiffers(from: now) }) {
            return back(row)
        }
        if let live, live.isOther(than: file, now) { return found(.other(file)) }
        return found(.same(file, now))
    }

    /// Every row of the photos taken at these times (digits only), wherever it is. One look through both tables, in the
    /// rare case that a row comes back.
    private func rows(captured times: [String]) async throws -> [String: [StoredRecord]] {
        try await readOnlyAccess { db in
            var rows: [String: [StoredRecord]] = [:]
            let found = try Row.fetchCursor(db, sql: """
                WITH times AS (SELECT value FROM json_each(?))
                SELECT \(StoredRecord.columns), updated_at FROM file_metadata WHERE captured IN times UNION ALL
                SELECT \(StoredRecord.columns), updated_at FROM set_aside WHERE captured IN times
                """, arguments: ["[\"" + times.joined(separator: "\",\"") + "\"]"])
            while let row = try found.next() {
                let record = StoredRecord(row, updatedAt: row[9])
                rows[record.camera.captured ?? "", default: []].append(record)
            }
            return rows
        }
    }

    /// Two photos swapped their names in the Finder, got new stars, and swapped back: the rows that come back have the
    /// older ones. So `row` gets the stars of a younger row (one of `others`) of the very same file under another name.
    /// Only on proof: a copy of the photo has the same size, dates and camera data, and stars of its own. So the
    /// other name must have lost the file, and the file itself must have stars and agree. Where the stars are only in
    /// the store nothing tells the photo from a copy that is gone, and `row` keeps its own.
    private static func withNewerStars(_ row: StoredRecord, _ file: FileNow, _ others: [StoredRecord]) -> StoredRecord {
        var newest = row
        for other in others where other.path != row.path && other.updatedAt > newest.updatedAt && other.hasProof
            && other.describes(file) && other.isBorn(with: file) {
            let hasStars = FileAttributes.rating(at: file.url) != nil || FileAttributes.flag(at: file.url) != nil
            guard hasStars, FileAttributes.record(at: file.url) == other.record else { continue }
            if let there = FileNow(URL(fileURLWithPath: other.path)), other.describes(there) { continue }
            newest = other
        }
        var row = row
        row.rating = newest.rating
        row.flagged = newest.flagged
        return row
    }

    private func remember(_ all: [Finding]) async throws {
        // While a photo is being replaced a read only answers. The new file can be another version of the same
        // shot: the row of the old one would be taken for it and be gone for Undo.
        let findings = all.filter { !replacing.contains($0.place.key) }
        guard !findings.isEmpty else { return }
        let applied = try await writer.write { db in
            try findings.filter { finding in
                let key = finding.place.key
                // Written meanwhile: that write looked for itself.
                let now = try Self.stored(key, in: db)
                guard now?.size == finding.live?.size, now?.mtime == finding.live?.mtime else { return false }
                switch finding.verdict {
                case .back(let row, let file):
                    try Self.setAside(key, in: db)
                    try db.execute(sql: "DELETE FROM set_aside WHERE path = ? AND size = ? AND mtime = ?",
                                   arguments: [key, row.size, row.mtime])
                    try Self.insert(key, row.record, file: file, camera: row.camera,
                                    proven: row.hasProof, in: db)
                case .other(let file):
                    try Self.setAside(key, in: db)
                    try Self.markSeen(key, file, in: db)
                case .same(let file, let camera):
                    if let live = finding.live {
                        try db.execute(sql: """
                            UPDATE file_metadata SET size = ?, mtime = ?, created = ?, captured = ?, exposure = ?,
                              proof_mtime = ? WHERE path = ?
                            """, arguments: [file.size, file.mtime, file.created,
                                             camera.captured ?? live.camera.captured,
                                             camera.exposure ?? live.camera.exposure, file.mtime, key])
                    }
                    try Self.markSeen(key, file, in: db)
                }
                return true
            }
        }
        addProof(applied.compactMap { if case .back(let row, _) = $0.verdict, !row.hasProof { $0.place } else { nil } })
        guard writeFileAttributes() else { return }
        // A restore leaves the attributes of the photo it replaced on the file.
        // Only on the very file that was looked at: a Replace can have put another photo at the path
        // since, and that one would take these for its own.
        for case .back(let row, let file) in applied.map(\.verdict) { FileAttributes.set(row.record, on: file) }
    }

    // MARK: - Making room

    /// Another photo is about to replace the one at `url` (Save As, Batch or
    /// Copy with Replace). Call it while the old photo is still there: it notes
    /// that photo's size, date, rating and flag, also when it has none, so an
    /// Undo gives it exactly its own back. Harmless if nothing is replaced.
    public func willReplace(_ url: URL) async throws {
        let key = try Self.key(for: url)
        replacing.insert(key)               // first: from now on a rating is noted (`ratedMeanwhile`)
        ratedMeanwhile[key] = nil
        let row = try await currentRows([Place(key: key, url: url)])[key]
        guard let file = FileNow(url) else { return endReplacing(key) }
        let camera = await HeaderLanes.reading(1).map([Place(key: key, url: url)], Self.readProof).first??.2
        let own = row?.record ?? FileAttributes.record(at: url)
        try await writer.write { db in
            try db.execute(sql: "DELETE FROM file_metadata WHERE path = ?", arguments: [key])
            try Self.insert(key, own, file: file, camera: camera ?? row?.camera ?? CameraFacts(),
                            proven: camera != nil, in: db)
            try Self.setAside(key, in: db)
            // Rows without a rating are only for Undo, which ends with the session.
            try db.execute(sql: "DELETE FROM set_aside WHERE rating = 0 AND flagged = 0 AND updated_at < ?",
                           arguments: [Date().timeIntervalSince1970 - 90 * 86_400])
        }
    }

    /// The Replace that `willReplace` announced is over, whatever came of it. `transfer` says so itself; this is
    /// for a photo whose place nothing took.
    public func replaceEnded(_ url: URL) {
        if let key = try? Self.key(for: url) { endReplacing(key) }
    }

    func endReplacing(_ key: String) {
        replacing.remove(key)
        noting.remove(key)
        ratedMeanwhile[key] = nil
    }

    /// The photo at `url` is in the Trash now, and its stars went with it. What the user sets for `url` until the
    /// Replace ends is still meant for that photo (`withRatedMeanwhile`).
    package func noteRatings(at url: URL) {
        guard let key = try? Self.key(for: url) else { return }
        noting.insert(key)
        ratedMeanwhile[key] = nil
    }

    /// `stars` of the photo that is, or was, being replaced at `url`, with what the user set since. Asked once.
    package func withRatedMeanwhile(_ stars: FileRecord, at url: URL) -> FileRecord {
        guard let key = try? Self.key(for: url), let own = ratedMeanwhile.removeValue(forKey: key) else { return stars }
        return FileRecord(rating: own.rating ?? stars.rating, flagged: own.flagged ?? stars.flagged)
    }

    // MARK: - Arriving

    /// `file` (a hidden copy, or the photo itself before a rename) is about to get the place `destination`.
    /// Notes the stars of `source` for it as a row that waits for its photo, found by size and date. After a crash
    /// the next read gives them to it. `rekey` or `copyMetadata` ends the note, or `didNotArrive`.
    public func willArrive(_ file: URL, withStarsOf source: URL, at destination: URL) async throws {
        let from = try Self.key(for: source), key = try Self.key(for: destination)
        guard from != key, let photo = FileNow(file) else { return }
        let stars = try await currentRows([Place(key: from, url: source)])[from]?.record ?? FileAttributes.record(at: source)
        guard stars != FileRecord() else { return }
        replacing.insert(key)               // until the report reads only answer, as in a Replace
        announced[key] = try await writer.write { db in
            // Beside the rows that are there, also one of the very same photo: it may be about the old photo.
            let taken = Set(try Double.fetchAll(db, sql: "SELECT mtime FROM set_aside WHERE path = ? AND size = ?", arguments: [key, photo.size]))
            var mtime = photo.mtime, step = 0.0
            while taken.contains(mtime) { step += 1; mtime = photo.mtime + step * 0.0001 }
            try db.execute(sql: "INSERT INTO set_aside (\(StoredRecord.columns), updated_at) VALUES (?, ?, ?, ?, ?, ?, NULL, NULL, ?, ?)",
                           arguments: [key, stars.rating, stars.flagged ? 1 : 0, photo.size, mtime, photo.created, StoredRecord.noteMark, Date().timeIntervalSince1970])
            return Announced(size: photo.size, mtime: mtime)
        }
    }

    public func didNotArrive(at destination: URL) async throws {
        let key = try Self.key(for: destination)
        endReplacing(key)
        guard let note = announced.removeValue(forKey: key) else { return }
        try await writer.write { db in try Self.end(note, key, in: db) }
    }

    struct Announced: Sendable {
        let size: Int64, mtime: Double
    }

    static func end(_ note: Announced?, _ key: String, in db: Database) throws {
        guard let note else { return }
        try db.execute(sql: "DELETE FROM set_aside WHERE path = ? AND size = ? AND mtime = ?", arguments: [key, note.size, note.mtime])
    }

    /// Moves the live row at `key`, if any, out of the way.
    static func setAside(_ key: String, in db: Database) throws {
        guard let live = try stored(key, in: db) else { return }
        // The table has one row for a path, size and date. An older row of the same photo makes room. One of
        // another photo with the same size and date must not: this row then gets a date a tenth of a
        // millisecond later, which still counts as the same date everywhere.
        let near = try Row.fetchAll(db, sql: """
            SELECT mtime, created, rating, flagged FROM set_aside WHERE path = ? AND size = ? AND mtime >= ? AND mtime < ?
            """, arguments: [key, live.size, live.mtime - 0.001, live.mtime + 1])
        var taken = Set<Double>()
        for row in near {
            let mtime: Double = row["mtime"], created: Double? = row["created"]
            let isSamePhoto = if let created, let own = live.created { abs(created - own) < 0.001 }
                              else { row["rating"] == live.rating && row["flagged"] == (live.flagged ? 1 : 0) }
            if isSamePhoto, abs(mtime - live.mtime) < 0.001 || created != nil {
                try db.execute(sql: "DELETE FROM set_aside WHERE path = ? AND size = ? AND mtime = ?", arguments: [key, live.size, mtime])
            } else {
                taken.insert(mtime)
            }
        }
        var mtime = live.mtime, step = 0.0
        while taken.contains(mtime) { step += 1; mtime = live.mtime + step * 0.0001 }
        try db.execute(sql: """
            INSERT OR REPLACE INTO set_aside (\(StoredRecord.columns), updated_at)
            SELECT path, rating, flagged, size, ?, created, captured, exposure, proof_mtime, ? FROM file_metadata WHERE path = ?
            """, arguments: [mtime, Date().timeIntervalSince1970, key])
        try db.execute(sql: "DELETE FROM file_metadata WHERE path = ?", arguments: [key])
    }

    static func hasSetAside(_ key: String, in db: Database) throws -> Bool {
        try Bool.fetchOne(db, sql: "SELECT 1 FROM set_aside WHERE path = ? LIMIT 1", arguments: [key]) ?? false
    }

    private static func markSeen(_ key: String, _ file: FileNow, in db: Database) throws {
        try db.execute(sql: "UPDATE set_aside SET seen_size = ?, seen_mtime = ? WHERE path = ?",
                       arguments: [file.size, file.mtime, key])
    }

    static func insert(_ key: String, _ record: FileRecord, file: FileNow?, camera: CameraFacts = CameraFacts(),
                       proven: Bool = false, in db: Database) throws {
        try db.cachedStatement(sql: """
            INSERT INTO file_metadata (\(StoredRecord.columns), updated_at) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            """).execute(arguments: [key, record.rating, record.flagged ? 1 : 0, file?.size ?? 0, file?.mtime ?? 0,
                             file?.created, camera.captured, camera.exposure, proven ? file?.mtime : nil,
                             Date().timeIntervalSince1970])
    }

    // MARK: - Proof

    /// Reads what the camera wrote for rows just rated, after the rating is
    /// stored: rating a whole folder must not wait for its headers. Until then
    /// the row has no proof and simply stays.
    func addProof(_ places: [Place]) {
        guard !places.isEmpty else { return }
        for place in places { proofQueue[place.key] = place.url }
        guard proofTask == nil else { return }
        proofTask = Task { [weak self] in
            while await self?.addNextProofs() == true {}
        }
    }

    /// What the camera wrote into the file at `place`. Nil when the file changed meanwhile.
    @Sendable private static func readProof(_ place: Place) -> (String, FileNow, CameraFacts)? {
        guard let file = FileNow(place.url), let camera = file.readCamera(),
              let after = FileNow(place.url), after.size == file.size, after.mtime == file.mtime else { return nil }
        return (place.key, file, camera)
    }

    private func addNextProofs() async -> Bool {
        guard !proofQueue.isEmpty else { proofTask = nil; return false }
        let batch = proofQueue.prefix(64).map { Place(key: $0.key, url: $0.value) }
        for place in batch { proofQueue[place.key] = nil }
        let read = await HeaderLanes.background.map(batch, Self.readProof).compactMap { $0 }
        try? await writer.write { db in
            for (key, file, camera) in read {
                // Only for the very file the row was written for.
                try db.execute(sql: """
                    UPDATE file_metadata SET captured = COALESCE(?, captured), exposure = COALESCE(?, exposure),
                      proof_mtime = mtime WHERE path = ? AND size = ? AND mtime = ?
                    """, arguments: [camera.captured, camera.exposure, key, file.size, file.mtime])
            }
        }
        return true
    }

    #if DEBUG
    /// Waits until every row rated so far has its proof (tests).
    func waitForProof() async { await proofTask?.value }
    #endif
}

/// Opens files away from the store and the database, a few at a time however
/// many callers there are.
final class HeaderLanes: Sendable {
    private static let many = HeaderLanes(lanes: 4, .userInitiated)
    /// So that one rating does not wait until hundreds of photos on a slow disk were looked at.
    private static let few = HeaderLanes(lanes: 2, .userInitiated)
    static func reading(_ count: Int) -> HeaderLanes { count > 16 ? many : few }
    static let background = HeaderLanes(lanes: 2, .utility)

    private let lanes: Int
    private let queue: OperationQueue

    private init(lanes: Int, _ qos: QualityOfService) {
        self.lanes = lanes
        queue = OperationQueue()
        queue.maxConcurrentOperationCount = lanes
        queue.qualityOfService = qos
    }

    /// The results come in any order.
    func map<T: Sendable, R: Sendable>(_ items: [T], _ body: @escaping @Sendable (T) -> R) async -> [R] {
        let results = OSAllocatedUnfairLock<[R]>(initialState: [])
        await each(items.count) { i in
            let result = body(items[i])
            results.withLock { $0.append(result) }
        }
        return results.withLock { $0 }
    }

    /// Apart from `map`, because the compiler makes a copy of that for every type it is used with.
    private func each(_ count: Int, _ body: @escaping @Sendable (Int) -> Void) async {
        let step = max(16, (count + lanes - 1) / lanes)
        await withTaskGroup(of: Void.self) { group in
            for start in stride(from: 0, to: count, by: step) {
                group.addTask {
                    await withCheckedContinuation { continuation in
                        self.queue.addOperation {
                            for i in start..<min(start + step, count) { autoreleasepool { body(i) } }
                            continuation.resume()
                        }
                    }
                }
            }
        }
    }
}

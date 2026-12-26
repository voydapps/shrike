//
//  OrientationWrites.swift
//  ShrikeUI
//
//  One line for everything that changes photo files from a window: rotate
//  and flip writes, the undo of a file version, Move, Trash, Rename and
//  their undos. All windows share it. What it promises:
//
//  * Work on one file runs in the order it was asked for. Two turns of one
//    photo both count, also from two windows; Copy, Move, Trash and Rename
//    take the turned photo; a turn pressed after a Move or Rename waits for
//    it and then goes to the photo's new place.
//  * "One file" is the real file: a linked folder, another spelling of
//    capitals or accents lead to the same place in the line.
//
//  Why nothing can wait for ever: each piece of work gets a number and the
//  list of the work before it, both in the same main-actor step that queues
//  it. It waits for nothing but members of that list (and tasks its caller
//  already had), so only for lower numbers. A circle would need someone who
//  waits for a higher one. The questions "which real file is this" follow
//  the same rule: each is answered with the answers of lower numbers. And
//  each piece leaves the line when its body ends, however it ends.
//
//  The gate of ShrikeIO (`FileWorkGate`: one operation of the app touches files
//  at a time) comes after this line, never before it: work that has its turn
//  here waits for the gate, and whoever holds the gate waits neither for this
//  line nor for the main thread. So the two can't wait for each other either.
//  One hanging disk does hold up everything behind the gate; `SlowWork` says so.
//
//  Which photo is it: a window can show a photo that has left its place
//  meanwhile. What counts is when the picture on the screen was read
//  (`Seen`), against when the photo left (`Place`):
//    * read before the work that moved it began: the picture is the photo
//      that left, whatever has its name now, and it is followed;
//    * read after the move was noted: it is what is at the name now;
//    * in between, or when a window knows only when it listed the folder:
//      another file at the name is a doubt.
//  It is followed only to a file that is proven to be the same one
//  (`FileStamp`, kept up to date when Shrike itself writes the photo). When in
//  doubt the turn fails and says so.
//
//  Copy waits in line but holds nobody up: a turn pressed during a long copy
//  is written at once.
//
//  Finding the real file needs the disk, and a lost network share can hang
//  for minutes. It is asked off the main thread and only for
//  `RealFile.patience`; after that the plain path counts. Until the share
//  answers, its folders are not asked again.
//

import Foundation
import ShrikeCore
import ShrikeEdit
import ShrikeIO
import os

@MainActor
enum OrientationWrites {

    enum Kind { case rotate, move, trash, copy }

    /// Opens once; everyone who waits goes on.
    @MainActor final class Gate {
        private(set) var isOpen = false
        private var waiting: [CheckedContinuation<Void, Never>] = []
        func open() {
            isOpen = true
            let all = waiting
            waiting = []
            for one in all { one.resume() }
        }
        func wait() async {
            guard !isOpen else { return }
            await withCheckedContinuation { waiting.append($0) }
        }
    }

    /// The real files a piece of work is about, and where a Move takes them.
    struct Files: Sendable {
        var keys: Set<String> = []
        var moves: [String: String] = [:]
        /// Key by plain path.
        var known: [String: String] = [:]
    }

    /// One piece of work in the line.
    @MainActor final class Entry {
        let number: UInt64
        let kind: Kind
        /// The window it came from.
        let owner: ObjectIdentifier?
        /// Paths as they were given, for questions that must not touch a disk.
        let plain: Set<String>
        /// It has left the line.
        let done = Gate()
        /// The window's next rotate may go: this one has ended, or it waits
        /// for a Move that may take minutes.
        let passed = Gate()
        fileprivate(set) var files: Task<Files, Never>!
        fileprivate var known: [String: String] = [:]
        /// The names the photos of a turn have, and had before they were moved.
        fileprivate var names: Set<String> = []
        /// When its own work on the files began.
        fileprivate var began = ReadMoment.now
        fileprivate var token: ActiveWork.Token?

        fileprivate init(number: UInt64, kind: Kind, owner: ObjectIdentifier?, plain: Set<String>) {
            self.number = number; self.kind = kind; self.owner = owner; self.plain = plain
        }

        /// Leaves the line early, before a question to the user. Safe to call
        /// more than once.
        func end() {
            guard !done.isOpen else { return }
            line.removeAll { $0 === self }
            if let token { ActiveWork.shared.end(token) }
            token = nil
            passed.open()
            done.open()
        }

        fileprivate func key(_ url: URL) -> String {
            let plain = RealFile.plain(url)
            return known[plain] ?? CanonicalPath.fold(plain)
        }

        /// Where photos are now; nil = in the Trash. Before `end`, so nobody
        /// changes the files before they are looked at.
        func went(_ moves: [(from: URL, to: URL?)]) async {
            let stamps = await RealFile.stamps(moves.compactMap(\.to))
            for move in moves { went(move.from, to: move.to, move.to.flatMap { stamps[$0] }) }
        }

        /// Photos that went to the Trash.
        func trashed(_ receipt: TrashReceipt) async {
            let items = receipt.items.map { item in
                (item.group.primary, item.files.first { $0.original == item.group.primary }?.trashed)
            }
            let stamps = await RealFile.stamps(items.compactMap(\.1))
            for (from, to) in items { went(from, to: nil, to.flatMap { stamps[$0] }) }
        }

        /// Photos a Replace took away. Call it when each new one has landed, and
        /// before `went`: the new ones have their names, a window can still show
        /// the old ones, and nobody waits for a Copy to end.
        func replaced(_ files: [ReplacedFile]) async {
            guard !files.isEmpty else { return }
            known.merge(await RealFile.keys(files.map(\.original))) { old, _ in old }
            let stamps = await RealFile.stamps(files.compactMap(\.trashed))
            for file in files { went(file.original, to: nil, file.trashed.flatMap { stamps[$0] }) }
        }

        private func went(_ from: URL, to: URL?, _ stamp: FileStamp?) {
            let old = key(from)
            guard let to else { return note(old, .trash(stamp), began) }
            // The folder's real place is known from the planned name, also
            // when the photo got another one ("x 2.jpg").
            let folder = known[RealFile.plain(to)].map { ($0 as NSString).deletingLastPathComponent }
                ?? known.first { ($0.key as NSString).deletingLastPathComponent == RealFile.plain(to.deletingLastPathComponent()) }
                    .map { ($0.value as NSString).deletingLastPathComponent }
            let new = folder.map { CanonicalPath.fold($0 + "/" + to.lastPathComponent) } ?? key(to)
            // Something is there now. What this work itself took away stays known.
            if places[new]?.began != began { places[new] = nil }
            if new != old { note(old, .at(to, new, stamp), began) }
        }
    }

    // MARK: The line

    /// Queued or running, lowest number first.
    private(set) static var line: [Entry] = []
    private static var lastNumber: UInt64 = 0

    private enum Spot { case at(URL, String, FileStamp?), trash(FileStamp?) }
    /// The photo left somewhere between `began` and `noted`. `since`: another
    /// photo had left the same name before; a picture read earlier is that one.
    private struct Place {
        var spot: Spot; let began, noted: ReadMoment; var since: ReadMoment?
        var stamp: FileStamp? { switch spot { case .at(_, _, let stamp), .trash(let stamp): stamp } }
    }

    /// What a window knows about the picture it shows.
    struct Seen: Equatable {
        /// When the file was read.
        let at: ReadMoment
        /// The very picture on the screen was read then. False: only the folder
        /// was, and a small picture may be newer.
        let isPicture: Bool
        /// The content the file had then; nil: not known.
        var stamp: FileContentStamp?
        /// The disk's number of the file; 0: not known.
        var number: UInt64 = 0

        init(at: ReadMoment, isPicture: Bool) { self.at = at; self.isPicture = isPicture }
        init(_ picture: FileRead) { at = picture.moment; isPicture = true; stamp = picture.stamp; number = picture.number }
    }

    /// Before and after each of Shrike's own turns and their undos, by the
    /// names the photo has had. The window that turned a photo shows the turn
    /// without reading the file again, and for the other windows it is the same
    /// photo still. Not without the name: a duplicate, or the next photo of a
    /// burst on a camera card, can have the very same size and date.
    private static var ownTurns: [(names: Set<String>, before: FileContentStamp, after: FileContentStamp)] = []

    /// The file at `url` still has the content of the picture, but for turns.
    private static func isAsSeen(_ url: URL, _ key: String, _ seen: Seen) async -> Bool {
        guard var stamp = seen.stamp, let now = await RealFile.read(url).stamp, stamp != now else { return true }
        for turn in ownTurns where turn.before == stamp && turn.names.contains(key) {
            stamp = turn.after
            if stamp == now { return true }
        }
        return false
    }

    /// After a write of Shrike that leaves the photo the same photo. `before`:
    /// its stamp right before.
    private static func turned(_ url: URL, _ names: Set<String>, from before: FileContentStamp?) async {
        let after = await RealFile.read(url).stamp
        guard let before, let after, before != after else { return }
        if ownTurns.count > 500 { ownTurns = [] }   // a turn too much refused is no harm
        ownTurns.append((names, before, after))
    }

    /// ⌫ is about the photo that is seen, not about the next one at its name. (When
    /// nothing is there, the Trash says so itself.)
    static func checkSeen(_ url: URL, _ seen: Seen, in entry: Entry, _ store: BackupStore?) async throws {
        let key = entry.key(url)
        if case .here(url) = await locate(url, key, seen: seen) {
            if await isAsSeen(url, key, seen) { return }
            // Another app changed its date or wrote into it: still the same file.
            if seen.number != 0, await RealFile.read(url).number == seen.number { return }
            // Written by a Batch, which tells no window. (This lets through another photo that
            // Shrike wrote last, when it got the name without a report.)
            if await store?.availability(for: url).latestDate != nil { return }
        }
        if await RealFile.exists(url) { throw changed(url) }
    }

    /// `group` as it is now, when it is the photo that was at `old` and is at `new`; its
    /// RAW too, when that has the new name as well. Nil: it is another one.
    static func renamed(_ group: ImageGroup, _ old: URL, to new: URL, _ seen: Seen, in entry: Entry) async -> ImageGroup? {
        guard seen.stamp != nil, await isAsSeen(new, entry.key(old), seen) else { return nil }
        if group.primary != old, await RealFile.exists(group.primary) { return nil }
        let stem = group.primary.deletingPathExtension().lastPathComponent.count, name = new.deletingPathExtension().path
        let all = FileOps.mapGroup(group) { URL(fileURLWithPath: name + $0.lastPathComponent.dropFirst(stem)) }
        if let other = all.companions.first?.url, !(await RealFile.exists(other)) { return ImageGroup(primary: new, primaryIsRAW: group.primaryIsRAW) }
        return ImageGroup(primary: new, companions: all.companions, primaryIsRAW: group.primaryIsRAW)
    }

    nonisolated private static func changed(_ url: URL) -> FileOpsError { .io(url, reason: "It was moved or changed meanwhile.") }

    /// Revert to Original: still the photo the windows show.
    static func revert(_ url: URL, _ name: String, in store: BackupStore, _ entry: Entry, on host: ToastHostView?) async throws -> BackupRecord {
        let before = await RealFile.read(url).stamp
        let record = try await SlowWork.watch("Reverting “\(FileNameFit.short(name))”", on: host) { try await store.revertToOriginal(url) }
        await turned(url, entry.names, from: before)
        return record
    }

    /// Why the Undo of a turn is refused right after ⌫.
    nonisolated static func inTrash(_ url: URL) -> FileOpsError { .io(url, reason: "It was moved to the Trash.") }

    /// Undo or Redo of a turn or another version of the photo that was at `url`. `inverse`
    /// gets what takes it back, or why nothing was done. Returns where the photo is.
    ///
    /// The photo is known by its backups: they go with it when Shrike moves or renames it,
    /// and they know the content Shrike wrote last. A file that is not surely this photo is
    /// never written: then nothing changes.
    static func restore(_ step: FileVersionStep, _ url: URL, into inverse: FileVersionStep, from store: BackupStore?, in entry: Entry,
                        host: ToastHostView?, scope: WindowWatcherScope?) async -> URL? {
        await step.task?.value
        do {
            guard let store, let record = step.record else { throw BackupError.backupMissing }
            // ⌘Z right after ⌫ can mean the turn before.
            let trashed: FileStamp? = if case .trash(let stamp)? = places[entry.key(url)]?.spot { stamp } else { nil }
            let done = try await SlowWork.watch("Undoing the change to “\(FileNameFit.short(url.lastPathComponent))”", on: host) {
                try await putBack(record, url, in: store, trashed, scope)
            }
            inverse.record = done.redo
            entry.names.insert(entry.key(done.at))
            await turned(done.at, entry.names, from: done.before)
            return done.at
        } catch {
            let problem = SaveCopy.undoFailed(url.lastPathComponent, error: error)
            inverse.problem = problem
            inverse.isAway = isAway(error)
            inverse.isInTrash = problem.hasSuffix(" It was moved to the Trash.")
            return nil
        }
    }

    /// The disk of the photo is not connected. Only then an Undo that failed stays: a
    /// photo or folder that is gone for good would stand before all older steps.
    static func isAway(_ error: any Error) -> Bool {
        guard case .io(let url, let reason)? = error as? FileOpsError else { return false }
        return reason.hasSuffix(" is no longer connected.") || FileOps.missingDisk(of: url) != nil
    }

    /// Finds the photo and writes it in one turn at the files, off the main thread, as
    /// everyone who holds the gate. `trashed`: the photo that went to the Trash from
    /// `url`, this one or another. `at`: `url` as the window spells it, when it is that file.
    @concurrent
    nonisolated private static func putBack(_ record: BackupRecord, _ url: URL, in store: BackupStore, _ trashed: FileStamp?, _ scope: WindowWatcherScope?)
        async throws -> (redo: BackupRecord?, at: URL, before: FileContentStamp?) {
        await FileWorkGate.shared.enter(.restore, at: url)
        defer { FileWorkGate.shared.leave() }
        guard let key = await store.chainKey(ofRecord: record.id) else { throw BackupError.backupMissing }
        let newest = await store.records(for: URL(fileURLWithPath: key)).first
        let filed = newest?.originalURL ?? url, folder = filed.deletingLastPathComponent(), real = SymbolicLink.realFile(of: url)
        let isFiled = RealFile.isThere(filed)
        let wentToTrash = filed.path.contains("/.Trash") && !url.path.contains("/.Trash") || trashed != nil && FileStamp(of: filed) == trashed
        // It is on a disk that is not connected: what is at the old name is a copy, and the backups are not about it.
        let isAway = !isFiled && FileOps.missingDisk(of: folder) != nil
        // Not at its place: perhaps it was put back in the Finder. Another file can have its name in the Trash by now.
        for file in [filed, real] where file == filed || !isAway && (wentToTrash || !isFiled) {
            var isSame = await store.chainStampMatches(chainAt: filed, file: file)
            // A write failed after its backup was made: the photo is as that backup.
            if isSame == nil, let newest { isSame = await store.isContent(of: newest, at: file) }
            guard isSame == true else { continue }
            if wentToTrash, file == filed { break }
            let at = CanonicalPath.key(real) == CanonicalPath.key(file) ? url : file
            scope?.ignore(paths: [at], for: .seconds(2))
            let before = FileRead(at).stamp
            await store.rekey(from: filed, to: file)
            guard let now = await store.records(for: file).first(where: { $0.id == record.id }) else { throw BackupError.backupMissing }
            return (try await store.restoreUnderGate(now).safety, at, before)
        }
        let isTaken = !isAway && RealFile.isThere(real)
        if wentToTrash, isFiled || !isTaken { throw inTrash(url) }
        if isFiled || isTaken { throw changed(url) }
        throw FileOpsError.io(filed, reason: RealFile.isThere(folder) ? "It is no longer in its folder." : "Its folder can't be found.")
    }

    /// Why a turn is refused.
    enum Refusal: Error {
        /// Nothing is at the place, and Shrike did not move it.
        case gone
        /// It left, and what is there now is not surely the same photo.
        case changed
    }
    /// Where photos went, by the key of their old place: for a turn pressed
    /// in a window that did not hear of the move yet.
    private static var places: [String: Place] = [:]
    private static var placeOrder: [String] = []
    private static let mostPlaces = 5000

    private static func note(_ key: String, _ spot: Spot, _ began: ReadMoment) {
        let last = places[key]
        var place = Place(spot: spot, began: began, noted: .now, since: last?.noted)
        // Put back in the Finder and moved again: it was the same photo before.
        if let stamp = last?.stamp, stamp == place.stamp { place.since = last?.since }
        places[key] = place
        if last == nil { placeOrder.append(key) }
        while placeOrder.count > mostPlaces { places[placeOrder.removeFirst()] = nil }
    }

#if DEBUG
    /// Test seam.
    static var countForTesting: Int { line.count }
#endif

    /// Queues `body`. `planned`: where a Move or Rename means to put its
    /// photos. `previous`: a task that must have ended before.
    @discardableResult
    private static func add(_ kind: Kind, _ urls: [URL], planned: [(from: URL, to: URL)] = [], owner: AnyObject? = nil,
                            after previous: Task<Void, Never>?, holdsQuit: Bool = false,
                            _ body: @escaping @MainActor (Entry) async -> Void) -> Task<Void, Never> {
        let before = line
        lastNumber &+= 1
        let entry = Entry(number: lastNumber, kind: kind, owner: owner.map(ObjectIdentifier.init), plain: Set(urls.map(RealFile.plain)))
        if holdsQuit { entry.token = ActiveWork.shared.begin(kind: .transfer, detail: "Waiting for earlier work") }
        entry.files = Task { @MainActor in await realFiles(urls, planned, before) }
        if kind != .copy { line.append(entry) }
        return Task { @MainActor in
            defer { entry.end() }
            await previous?.value
            entry.known = await entry.files.value.known
            await waitForTurn(entry, before)
            entry.began = .now
            guard kind == .rotate else { return await body(entry) }
            // The same photo with new content: its remembered places stay true.
            let keys = await entry.files.value.keys
            let remembered = places.filter { if case .at(_, let key, _) = $0.value.spot { keys.contains(key) } else { false } }.map(\.key)
            let before = await stamps(of: remembered)
            entry.names = keys.union(remembered)
            await body(entry)
            guard !remembered.isEmpty else { return }
            let after = await stamps(of: remembered)
            for key in remembered where before[key] != nil && places[key]?.stamp == before[key] { if let after = after[key] { rewrote(key, after) } }
        }
    }

    private static func stamps(of remembered: [String]) async -> [String: FileStamp] {
        let urls = remembered.compactMap { key -> (String, URL)? in
            if case .at(let url, _, _)? = places[key]?.spot { return (key, url) } else { return nil }
        }
        guard !urls.isEmpty else { return [:] }
        let stamps = await RealFile.stamps(urls.map(\.1))
        return Dictionary(uniqueKeysWithValues: urls.compactMap { key, url in stamps[url].map { (key, $0) } })
    }

    /// A window that knows the photo by its old name `key` has seen it as it was before.
    private static func rewrote(_ key: String, _ after: FileStamp) {
        guard var place = places[key], case .at(let url, let new, let before?) = place.spot, before != after else { return }
        place.spot = .at(url, new, after)
        places[key] = place
        ownTurns.append(([key], content(before), content(after)))
    }

    /// Calculated as Foundation does it: another way is a microsecond off now and then.
    static func content(_ stamp: FileStamp) -> FileContentStamp {
        FileContentStamp(size: stamp.size, modified: Date(timeIntervalSinceReferenceDate: Double(stamp.modifiedSeconds - 978_307_200) + 1e-9 * Double(stamp.modifiedNanoseconds)))
    }

    /// Shrike saved the photo at `url`, outside the line: for the other windows it is
    /// still the photo they show, and its remembered places stay true.
    static func rewrote(_ url: URL, _ before: FileStamp?, _ after: FileStamp?) async {
        guard let before, let after else { return }
        ownTurns.append((Set(await RealFile.keys([url]).values), content(before), content(after)))
        for (key, place) in places where place.stamp == before { rewrote(key, after) }
    }

    /// The photo read at `url` then has left since. By the plain path: no disk.
    static func hasLeft(_ url: URL, since read: ReadMoment) -> Bool {
        places[CanonicalPath.fold(RealFile.plain(url))].map { $0.noted > read } ?? false
    }

    private static func realFiles(_ urls: [URL], _ planned: [(from: URL, to: URL)], _ before: [Entry]) async -> Files {
        var files = Files()
        files.known = await RealFile.keys(urls + planned.flatMap { [$0.from, $0.to] })
        func key(_ url: URL) -> String { files.known[RealFile.plain(url)] ?? CanonicalPath.fold(RealFile.plain(url)) }
        files.keys = Set(urls.map(key))
        // A photo that moved already, or that earlier work is going to move,
        // is also the photo at its new place.
        for start in files.keys {
            var at = start
            for _ in 0..<8 { guard case .at(_, let next, _)? = places[at]?.spot else { break }; files.keys.insert(next); at = next }
        }
        for other in before where !other.done.isOpen && other.kind == .move {
            let moves = await other.files.value.moves
            for old in files.keys { if let new = moves[old] { files.keys.insert(new) } }
        }
        for move in planned {
            files.moves[key(move.from)] = key(move.to)
            files.keys.insert(key(move.to))
        }
        return files
    }

    private static func waitForTurn(_ entry: Entry, _ before: [Entry]) async {
        if entry.kind == .rotate, let owner = entry.owner,
           let last = before.last(where: { $0.kind == .rotate && $0.owner == owner }) {
            await last.passed.wait()   // the window's Undo list keeps the order of the presses
        }
        let mine = await entry.files.value.keys
        for other in before where !other.done.isOpen {
            guard !(await other.files.value.keys.isDisjoint(with: mine)) else { continue }
            if other.kind != .rotate { entry.passed.open() }
            await other.done.wait()
        }
    }

    // MARK: What windows call

    /// A rotate or flip write, or the undo of a file version.
    static func rotate(_ urls: [URL], owner: AnyObject?, after previous: Task<Void, Never>? = nil,
                       _ body: @escaping @MainActor (Entry) async -> Void) -> Task<Void, Never> {
        add(.rotate, urls, owner: owner, after: previous, body)
    }

    /// Copy, Move, Trash, Rename and their undos. Turns still in their quiet
    /// period are written first. `holdsQuit`: it counts as running from the
    /// key press, so ⌘Q in between can't drop it (a copy or move has its own
    /// reservation for this).
    static func fileWork(_ kind: Kind, _ urls: [URL], planned: [(from: URL, to: URL)] = [],
                         after previous: Task<Void, Never>?, holdsQuit: Bool = true,
                         _ body: @escaping @MainActor (Entry) async -> Void) -> Task<Void, Never> {
        writeWaitingTurns()
        return add(kind, urls, planned: planned, after: previous, holdsQuit: holdsQuit, body)
    }

    /// Undo of a copy (the copies go) or a move (the photos go back).
    static func undoTransfer(_ receipt: FileOpReceipt, after previous: Task<Void, Never>?,
                             _ body: @escaping @MainActor (Entry) async -> Void) -> Task<Void, Never> {
        fileWork(receipt.kind == .move ? .move : .trash, receipt.items.map(\.result.primary) + receipt.notPutBack.map(\.original),
                 planned: receipt.kind == .move ? receipt.items.map { ($0.result.primary, $0.source.primary) } : [],
                 after: previous, body)
    }

    /// What the Undo really did, also after a failure: a photo can come back
    /// under another name, or stay.
    static func undone(_ receipt: FileOpReceipt, _ done: TransferPlaces.Undone, _ entry: Entry) async {
        await entry.went(receipt.items.compactMap { item in
            let from = item.result.primary
            guard receipt.kind == .move else { return done.removed.contains(from) ? (from, nil) : nil }
            return done.newPlace(of: from).map { (from, $0) }
        })
        entry.end()
    }

    /// Before the photos are read for something else (Print).
    static func finishTurns(of urls: [URL]) -> Task<Void, Never> {
        writeWaitingTurns()
        return add(.copy, urls, after: nil) { _ in }
    }

    /// The same, and where the photos are then: one of them may be on its way
    /// to another folder.
    static func finishTurnsAndFind(_ urls: [URL]) async -> [URL] {
        let seen = Seen(at: .now, isPicture: true)
        writeWaitingTurns()
        var found = urls
        await add(.copy, urls, after: nil) { entry in
            for (index, url) in urls.enumerated() {
                if case .here(let place) = await find(url, entry.key(url), seen: seen) { found[index] = place }
            }
        }.value
        return found
    }

    /// Every window's, whatever the photo: telling which of them are the same
    /// file would need the disk, and they are due within half a second.
    private static func writeWaitingTurns() {
        for viewer in WindowCoordinator.shared.viewers { viewer.flushPendingOrientation() }
        for browser in WindowCoordinator.shared.browsers { browser.flushPendingOrientation() }
        for compare in WindowCoordinator.compareWindows { for pane in compare.panes { compare.flushPendingOrientation(pane) } }
    }

    /// The photo is about to go to the Trash. By the plain path: no disk.
    static func isGoingToTrash(_ url: URL) -> Bool {
        let plain = RealFile.plain(url)
        return line.contains { $0.kind == .trash && $0.plain.contains(plain) }
    }

    /// The turns `owner` still has to write to `url`.
    static func writes(to url: URL, by owner: AnyObject) async {
        let plain = RealFile.plain(url), owner = ObjectIdentifier(owner)
        for entry in line where entry.kind == .rotate && entry.owner == owner && entry.plain.contains(plain) { await entry.done.wait() }
    }

    /// Photos on their way to the Trash. `body` hands over what it asks for once
    /// the files are done. While that takes long, also while it waits for other
    /// work, a card says `what`. Returns the work, and that it comes after `chain`.
    static func trash(_ urls: [URL], _ what: String, on host: ToastHostView?, after order: Task<Void, Never>?, in chain: Task<Void, Never>?,
                      _ body: @escaping @MainActor (Entry, Gate) async -> Void) -> (work: Task<Void, Never>, chain: Task<Void, Never>) {
        let done = Gate()
        let work = fileWork(.trash, urls, after: order) { entry in
            await body(entry, done)
            done.open()
        }
        Task { await SlowWork.watch(what, on: host) { await done.wait() } }
        return (work, chain == nil || chain == order ? work : joined(chain, work))
    }

    static func joined(_ first: Task<Void, Never>?, _ second: Task<Void, Never>) -> Task<Void, Never> {
        guard let first else { return second }
        return Task { await first.value; await second.value }
    }

    // MARK: One turn

    enum Turned {
        /// Written to the photo where it is now, which may not be where it was.
        case written(URL, LosslessRotateResult)
        case inTrash
        case failed(any Error)
    }

    /// The file's type can be turned without encoding it again. True also when
    /// nothing is at `url` any more: the photo may have moved, `turn` finds out.
    static func canTurn(_ url: URL) -> Bool {
        if LosslessRotator.isSupported(url) { return true }
        var info = stat()
        return lstat(url.path, &info) != 0 && errno == ENOENT
    }

    private enum Found { case here(URL), inTrash, refused(Refusal) }

    /// The photo a window shows, read at `url`. What is known of its way can be about
    /// another photo that had the name later.
    private static func find(_ url: URL, _ key: String, seen: Seen) async -> Found {
        let found = await locate(url, key, seen: seen)
        if case .here(let at) = found, !(await isAsSeen(at, key, seen)) { return .refused(.changed) }
        return found
    }

    private static func locate(_ url: URL, _ key: String, seen: Seen) async -> Found {
        let there = await RealFile.exists(url)
        guard var place = places[key], place.noted > seen.at else {
            guard there else { return .refused(.gone) }
            return .here(url)    // perhaps changed or swapped outside Shrike since the picture was read
        }
        if there {
            // Put back in the Finder?
            if let stamp = place.stamp, await RealFile.stamps([url])[url] == stamp { return .here(url) }
            guard seen.isPicture, seen.at < place.began else { return .refused(.changed) }
        }
        if let since = place.since, since > seen.at { return .refused(.changed) }
        for _ in 0..<8 {
            guard case .at(let at, let next, let proof) = place.spot else {
                if case .trash(_?) = place.spot, !there { return .inTrash }
                return .refused(.changed)   // or deleted, on a disk without a Trash
            }
            if let proof, await RealFile.stamps([at])[at] == proof { return .here(at) }
            guard let further = places[next], further.noted > place.noted else { break }
            place = further
        }
        return .refused(.changed)
    }

    /// Writes `ops` to the photo a window shows, read at `url` (`seen`).
    static func turn(_ url: URL, _ ops: [OrientationOp], seen: Seen, with rotator: LosslessRotator, in entry: Entry, host: ToastHostView? = nil,
                     willWrite: (URL) -> Void) async -> Turned {
        let at: URL
        switch await find(url, entry.key(url), seen: seen) {
        case .here(let place): at = place
        case .inTrash: return .inTrash
        case .refused(let why): return .failed(why)
        }
        willWrite(at)
        var results: [LosslessRotateResult] = []
        do {
            for op in ops {
                let name = FileNameFit.short(at.lastPathComponent)
                let before = await RealFile.read(at).stamp
                results.append(try await SlowWork.watch("Rotating “\(name)”", on: host) {
                    try await rotator.apply(op, to: at)
                })
                await turned(at, entry.names, from: before)
            }
            return results.first.map { .written(at, $0) } ?? .failed(LosslessRotateError.transformFailed(underlying: ""))
        } catch {
            if let first = results.first { _ = try? await rotator.undo(first) }
            return .failed(error)
        }
    }
}

// MARK: - Which file is it really

/// One key per file on the disk. Every call here that touches a disk runs
/// off the main thread.
enum RealFile {

    /// How long the disk may take to say which file a path leads to.
    nonisolated(unsafe) static var patience: TimeInterval = 2
    /// Test seam: the disk call.
    nonisolated(unsafe) static var resolve: @Sendable (String) -> String? = realPath

    /// No disk.
    static func plain(_ url: URL) -> String { withoutPrivate(url.standardizedFileURL.path) }

    /// /private/var and /var are one folder. The system leaves "/private" out
    /// only for a file that is there, so a photo had another name once it left.
    private static func withoutPrivate(_ path: String) -> String {
        ["/private/var/", "/private/tmp/", "/private/etc/"].contains(where: path.hasPrefix) ? String(path.dropFirst(8)) : path
    }

    /// Follows every link; nil when nothing is there.
    @Sendable static func realPath(_ path: String) -> String? {
        guard let found = realpath(path, nil) else { return nil }
        defer { free(found) }
        return String(cString: found)
    }

    /// Folders whose disk did not answer in time, until it does.
    private static let silent = OSAllocatedUnfairLock(initialState: Set<String>())

    @Sendable private static func folder(_ path: String) -> String { (path as NSString).deletingLastPathComponent }

    /// Key by plain path. A photo that is gone keeps the key it had: its
    /// folder's real place and its own name. Capitals and accents are folded;
    /// on a disk that tells them apart two photos may then share a key, which
    /// only means they wait for each other.
    static func keys(_ urls: [URL]) async -> [String: String] {
        let paths = Array(Set(urls.map(plain)))
        guard !paths.isEmpty else { return [:] }
        let asked = silent.withLock { quiet in paths.filter { !quiet.contains(folder($0)) } }
        let folders = Set(asked.map(folder))
        // Filled while the disk answers; read when it is done or time is up.
        let answers = OSAllocatedUnfairLock(initialState: [String: String]())
        if !asked.isEmpty {
            let resolve = self.resolve
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                let answered = OSAllocatedUnfairLock(initialState: false)
                @Sendable func goOn() -> Bool {
                    guard answered.withLock({ let first = !$0; $0 = true; return first }) else { return false }
                    continuation.resume()
                    return true
                }
                DispatchQueue.global(qos: .userInitiated).async {
                    var real: [String: String] = [:]
                    for one in folders { real[one] = resolve(one) ?? one }
                    let found = real
                    answers.withLock { all in for path in asked { all[path] = found[folder(path)]! + "/" + (path as NSString).lastPathComponent } }
                    for path in asked { if let own = resolve(path) { answers.withLock { $0[path] = own } } }
                    silent.withLock { $0.subtract(folders) }
                    _ = goOn()
                }
                DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + patience) {
                    if goOn() { silent.withLock { $0.formUnion(folders) } }
                }
            }
        }
        let found = answers.withLock { $0 }
        return Dictionary(uniqueKeysWithValues: paths.map { ($0, CanonicalPath.fold(withoutPrivate(found[$0] ?? $0))) })
    }

    static func stamps(_ urls: [URL]) async -> [URL: FileStamp] {
        guard !urls.isEmpty else { return [:] }
        return await Task.detached(priority: .userInitiated) {
            var stamps: [URL: FileStamp] = [:]
            for url in urls { stamps[url] = FileStamp(of: url) }
            return stamps
        }.value
    }

    /// The content the file has now. Off the main thread.
    static func read(_ url: URL?) async -> FileRead {
        guard let url else { return .now }
        return await Task.detached(priority: .userInitiated) { FileRead(url) }.value
    }

    static func exists(_ url: URL) async -> Bool {
        await Task.detached(priority: .userInitiated) { isThere(url) }.value
    }

    /// The same, for work that is off the main thread already.
    static func isThere(_ url: URL) -> Bool { var info = stat(); return lstat(url.path, &info) == 0 }
}

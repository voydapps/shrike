//
//  TransferPlaces.swift
//  ShrikeUI
//
//  What is said when a copy, a move or its Undo leaves photos in another
//  place than one would look: an old photo that is only in the backups or in
//  the Trash, a file that could not be moved back, a photo in both folders.
//  The safe part comes first and the reason last, because a narrow window
//  cuts the end. An old photo with no copy left is the exception: that comes
//  before everything else. Pure texts.
//

import Foundation
import os
import ShrikeCore
import ShrikeIO

enum TransferPlaces {

    enum Action: Equatable, Sendable { case copy, move, undo }

    struct Note: Equatable, Sendable {
        /// The most important place, as a full message.
        var text: String
        /// The other places, when there are several kinds at once.
        var rest: [String] = []
        /// The files "Show in Finder" selects; empty: no such button.
        var show: [URL] = []
        /// Some old photos are only in the backups.
        var offersKept = false
        var isError = true
        /// For a window without a list.
        var full: String { ([text] + rest).joined(separator: " ") }
    }

    /// In the order they are told.
    private enum Kind: CaseIterable { case withoutCopy, inBackups, inTrash, notMovedBack, inBoth }

    private static func files(_ kind: Kind, _ left: TransferLeftovers) -> [URL] {
        switch kind {
        case .withoutCopy: left.withoutCopy
        case .inBackups: left.inBackups
        case .inTrash: left.inTrash
        case .notMovedBack: left.notMovedBack.map(\.to)
        case .inBoth: left.inBoth.map(\.to)
        }
    }
    private static func kinds(_ left: TransferLeftovers) -> [Kind] { Kind.allCases.filter { !files($0, left).isEmpty } }

    /// The error's reason without the places, which are told in their own words.
    static func reason(_ error: any Error) -> String? {
        if case .notUndone(_, let cause)? = error as? FileOpsError { return ErrorReason.sentence(cause) }
        return ErrorReason.sentence(error)
    }

    // MARK: One photo, or an Undo

    /// nil when every file is where one would look for it.
    static func note(_ action: Action, _ error: any Error, receipt: FileOpReceipt?) -> Note? {
        guard case .notUndone(let left, let cause)? = error as? FileOpsError, let first = kinds(left).first else { return nil }
        let all = kinds(left).map { sentence($0, left, action, cause) }
        var note = Note(text: all[0], rest: Array(all.dropFirst()), offersKept: !left.inBackups.isEmpty)
        if first == .inTrash {
            let replaced = (receipt?.items.flatMap(\.replaced) ?? []) + (receipt?.notPutBack ?? [])
            note.show = replaced.filter { left.inTrash.contains($0.original) }.compactMap(\.trashed)
        } else if first == .notMovedBack {
            note.show = left.notMovedBack.map(\.to)
        } else if first == .inBoth {
            note.show = left.inBoth.map(\.to)
        }
        return note
    }

    private static func sentence(_ kind: Kind, _ left: TransferLeftovers, _ action: Action, _ cause: FileOpsError) -> String {
        // RAW, JPEG and sidecar are one photo for the user.
        let photos = ImageGrouping.group(files(kind, left), options: .init(keepOrphanCompanions: true))
        let one = photos.count == 1
        let name = one ? "“\(FileNameFit.short(photos[0].displayName))”" : "\(photos.count) photos"
        let old = one ? "The old \(name)" : "\(photos.count) old photos"
        let folder = left.notMovedBack.first?.to.deletingLastPathComponent().lastPathComponent ?? ""
        // That a photo is gone has its own words.
        let because: String? = if case .notFound = cause { nil } else { ErrorReason.sentence(cause) }
        switch kind {
        case .withoutCopy:
            return "\(old) could not be put back, and there is no copy of \(one ? "it" : "them")."
        case .notMovedBack:
            return "\(name) \(one ? "is" : "are") safe, but \(one ? "it is" : "they are") now in “\(folder)” and could not be moved back."
        case .inBoth:
            let what = action == .undo ? "Undo" : action == .copy ? "The copy" : "The move"
            let halfway = "\(name) \(one ? "is" : "are") in both folders. \(what) stopped halfway"
            return cause.failureReason.map { halfway + ": \($0)." } ?? halfway + "."
        case .inBackups, .inTrash:
            let place = kind == .inBackups ? "in Shrike's backups" : "in the Trash"
            let safe = "\(old) \(one ? "is" : "are") safe \(place)"
            if action == .undo {
                return [safe + ", but Undo could not put \(one ? "it" : "them") back.", because].compactMap { $0 }.joined(separator: " ")
            }
            let new = "\(safe). The new one was not \(action == .copy ? "copied" : "moved")"
            return cause.failureReason.map { new + ": \($0)." } ?? new + "."
        }
    }

    /// Why a moved photo is in the old folder too: it was changed meanwhile, by
    /// another app or by a save in another window; or, between two network
    /// disks, no safety copy could be made. Nothing is missing, so this is no error.
    private enum WhyKept: Int, CaseIterable {
        case changed, noRoom, noCopy
        init?(_ error: (any Error)?) {
            switch error as? FileOpsError {
            case .changedDuringMove?: self = .changed
            case .keptWithoutSafetyCopy(_, let noRoom)?: self = noRoom ? .noRoom : .noCopy
            default: return nil
            }
        }
    }
    private static let noRoom = "There was not enough free space on the startup disk for a safety copy"

    static func inBoth(_ item: FileOpReceipt.Item, _ error: (any Error)?) -> Note {
        let from = item.source.primary.deletingLastPathComponent().lastPathComponent
        let name = item.keptSources.contains(item.source.primary) ? item.source.displayName : item.keptSources.first?.lastPathComponent ?? item.source.displayName
        let why = switch WhyKept(error) ?? (item.isKeptForLackOfRoom ? .noRoom : .changed) {
        case .changed: "It was changed during the move, so Shrike did not"
        case .noRoom: "\(noRoom), so Shrike did not"
        case .noCopy: "Shrike could not make a safety copy, so it did not"
        }
        return Note(text: "“\(FileNameFit.short(name))” is in both folders. \(why) delete it from “\(from)”.",
                    show: item.keptSources, isError: false)
    }

    // MARK: Several photos

    /// Goes before "Copied 38 of 40 photos …"; nil when there is nothing of this.
    static func lead(_ failures: [TransferMiss], folder: URL) -> String? {
        let left = failures.compactMap { miss -> TransferLeftovers? in
            if case .notUndone(let left, _)? = miss.error as? FileOpsError { return left } else { return nil }
        }
        for kind in Kind.allCases {
            let n = left.filter { !files(kind, $0).isEmpty }.count
            guard n > 0 else { continue }
            let old = n == 1 ? "The old photo of 1 of them" : "The old photos of \(n) of them"
            let be = n == 1 ? "is" : "are"
            switch kind {
            case .withoutCopy: return "\(old) could not be put back, and there is no copy."
            case .inBackups: return "\(old) \(be) safe in Shrike's backups."
            case .inTrash: return "\(old) \(be) safe in the Trash."
            case .notMovedBack: return "\(n) of them \(be) safe, but now partly in “\(folder.lastPathComponent)”."
            case .inBoth: return "\(n) of them \(be) in both folders."
            }
        }
        return nil
    }

    static func offersKept(_ failures: [TransferMiss]) -> Bool {
        failures.contains { if case .notUndone(let left, _)? = $0.error as? FileOpsError { !left.inBackups.isEmpty } else { false } }
    }

    /// "2 of them are in both folders, because they were changed during the move."
    /// One sentence for each reason.
    static func inBothSentence(_ photos: [TransferMiss]) -> String? {
        let sentences = WhyKept.allCases.compactMap { why -> String? in
            let n = photos.filter { (WhyKept($0.error) ?? .changed) == why }.count
            guard n > 0 else { return nil }
            return "\(n) of them \(n == 1 ? "is" : "are") in both folders, because \(because(why, n, "during"))."
        }
        return sentences.isEmpty ? nil : sentences.joined(separator: " ")
    }

    private static func because(_ why: WhyKept, _ n: Int, _ when: String) -> String {
        let copies = n == 1 ? "a safety copy" : "safety copies"
        return switch why {
        case .changed: "\(n == 1 ? "it was" : "they were") changed \(when) the move"
        case .noRoom: "there was not enough free space on the startup disk for \(copies)"
        case .noCopy: "Shrike could not make \(copies)"
        }
    }

    /// "“a.jpg” is locked. …" without the name, which is said before, or is not the same for all.
    private static func reason(_ miss: TransferMiss, _ words: String, _ it: String) -> String? {
        let name = "“\(miss.group.displayName)” is"
        guard let text = reason(miss.error), text.hasPrefix(name) else { return reason(miss.error) }
        return words + text.dropFirst(name.count).replacingOccurrences(of: "Unlock it", with: "Unlock " + it)
    }

    /// Of several photos: a reason that differs only in the name is one for all of them.
    static func reasons(_ failures: [TransferMiss]) -> [String?] {
        failures.map { failures.count > 1 ? reason($0, "They are", "them") : reason($0.error) }
    }

    /// The line of one photo in the list, after its name.
    static func listLine(_ verb: FileVerb, _ miss: TransferMiss) -> String? {
        switch miss.error as? FileOpsError {
        case .changedDuringMove?:
            return "In both folders. The newest version is in “\(miss.group.primary.deletingLastPathComponent().lastPathComponent)”."
        case .keptWithoutSafetyCopy(_, let lacksRoom)?:
            return "In both folders. " + (lacksRoom ? noRoom : "Shrike could not make a safety copy") + "."
        case .notUndone(let left, _)?:
            let places = kinds(left).map { kind -> String in
                switch kind {
                case .withoutCopy: "The old photo could not be put back, and there is no copy of it."
                case .inBackups: "The old photo is safe in Shrike's backups."
                case .inTrash: "The old photo is safe in the Trash."
                case .notMovedBack: left.notMovedBack.map { "“\($0.to.lastPathComponent)”" }.joined(separator: ", ")
                    + " \(left.notMovedBack.count == 1 ? "is" : "are") now in “\(left.notMovedBack[0].to.deletingLastPathComponent().lastPathComponent)” and could not be moved back."
                case .inBoth: "It is in both folders."
                }
            }
            return (["Not \(verb == .copy ? "copied" : "moved")."] + places + [reason(miss.error)].compactMap { $0 }).joined(separator: " ")
        default: return reason(miss, "It is", "it")
        }
    }

    // MARK: Undo of a move

    /// What an Undo did to the files, also one that failed halfway.
    struct Undone: Sendable {
        var moved: [FileMove] = []
        var removed: Set<URL> = []
        /// Files that are there again.
        var added: Set<URL> = []
        /// All of them, the one that was thrown first.
        var errors: [FileOpsError] = []
        /// Photos whose backup information could not be saved.
        var notSaved = 0
        /// Photos that stayed although a copy went back: changed meanwhile, or no safety copy could be made.
        var kept: Set<URL> {
            Set(errors.flatMap { why -> [URL] in
                switch why {
                case .changedDuringMove(let urls), .keptWithoutSafetyCopy(let urls, _): urls
                default: []
                }
            })
        }

        var isNothing: Bool { moved.isEmpty && removed.isEmpty && added.isEmpty }

        /// nil: it is still where it was.
        func newPlace(of url: URL) -> URL? { kept.contains(url) ? nil : moved.first { $0.from == url }?.to }
    }

    /// Runs an Undo and also returns where the files went: a photo comes back
    /// under a new name when its own was taken meanwhile.
    @MainActor static func watching(_ ops: FileOps, _ undo: @MainActor () async throws -> Int) async -> (result: Result<Int, any Error>, done: Undone) {
        let changes = OSAllocatedUnfairLock(initialState: Undone())
        // No queue: the post must never wait for the main thread.
        let observer = NotificationCenter.default.addObserver(forName: FileOps.didChangeNotification, object: ops, queue: nil) { note in
            guard let change = note.userInfo?[FileOps.changeKey] as? FileOpsChange, change.kind == .undoMove || change.kind == .undoCopy else { return }
            changes.withLock {
                $0.moved += change.moved; $0.removed.formUnion(change.removed); $0.added.formUnion(change.added)
                $0.errors += change.errors; $0.notSaved += change.backupsNotSaved
            }
        }
        defer { NotificationCenter.default.removeObserver(observer) }
        do { return (.success(try await undo()), changes.withLock { $0 }) } catch {
            return (.failure(error), changes.withLock { $0 })
        }
    }

    /// What to say after an Undo with an error, nil when `undoFailed` is enough.
    /// First the old photos and where they are, then what else went wrong, last
    /// the photos that are back and also still at the other place: those are no
    /// failure.
    static func note(_ failure: any Error, _ receipt: FileOpReceipt, _ done: Undone) -> Note? {
        var left = TransferLeftovers(), firstCause: FileOpsError?, reasons: [String] = [], gone: [URL] = []
        let there = receipt.destination.lastPathComponent
        func reason(_ error: FileOpsError) {
            if let line = ErrorReason.sentence(error), !reasons.contains(line) { reasons.append(line) }
        }
        var wrong = 0, kept = [0, 0, 0]
        for error in done.errors {
            if let why = WhyKept(error) { kept[why.rawValue] += 1; continue }
            wrong += 1
            switch error {
            case .notUndone(let places, let cause):
                left.add(places)
                firstCause = firstCause ?? cause
                guard case .notFound(let url) = cause else { reason(cause); continue }
                // Its old photo is told with the places. Or the photo itself is in the backups: then it is not gone.
                if !places.inBackups.contains(url) || receipt.items.contains(where: { $0.replaced.contains { $0.original == url } }) { gone.append(url) }
            case .notFound(let url): gone.append(url)
            default: reason(error)
            }
        }
        var note = firstCause.flatMap { TransferPlaces.note(.undo, FileOpsError.notUndone(left, cause: $0), receipt: receipt) }
        // The first of them is in the sentence about the places.
        if note != nil, let first = reasons.first, note?.full.contains(first) == true { reasons.removeFirst() }
        var parts: [String] = []
        let added = Set(done.added.map(RealFile.plain)), back = gone.filter { added.contains(RealFile.plain($0)) }
        if wrong == 1, note == nil, back.isEmpty, done.moved.isEmpty, done.removed.isEmpty { return nil }
        if gone.count == 1 { parts.append("“\(FileNameFit.short(gone[0].lastPathComponent))” no longer exists, so Undo could not bring it back.") }
        if gone.count > 1 { parts.append("\(gone.count) photos no longer exist, so Undo could not bring them back.") }
        if back.count == 1 { parts[0] += " The old “\(FileNameFit.short(back[0].lastPathComponent))” is back in “\(there)”." }
        if back.count > 1 { parts[0] += " \(back.count) old photos are back in “\(there)”." }
        if !reasons.isEmpty {
            // Some of them are done: say how many.
            let done = receipt.items.filter { item in done.removed.contains(item.result.primary) || done.moved.contains { $0.from == item.result.primary } }.count
            let lead = done == 0 ? "Couldn't undo." : "Undo \(receipt.kind == .copy ? "removed" : "brought back") \(done) of \(receipt.items.count) photos."
            parts.append(((note == nil && gone.isEmpty ? [lead] : []) + reasons).joined(separator: " "))
        }
        let stayed = done.kept, photos = receipt.items.filter { !stayed.isDisjoint(with: $0.result.allURLs) }, n = photos.count
        if let first = photos.first {
            let from = first.source.primary.deletingLastPathComponent().lastPathComponent
            var line = receipt.items.count == 1 ? "“\(FileNameFit.short(first.source.displayName))” is back in “\(from)”, but it is"
                : wrong > 0 ? "\(n) of the photos that are back \(n == 1 ? "is" : "are")"
                : "The photos are back in “\(from)”, but \(n) of them \(n == 1 ? "is" : "are")"
            line += " also still in “\(there)”."
            for why in WhyKept.allCases {
                let count = kept[why.rawValue], reason = because(why, count, "after")
                if count == n { line += " \(reason.prefix(1).uppercased())\(reason.dropFirst())." }
                else if count > 0 { line += " \(count) of them: \(reason)." }
            }
            parts.append(line)
        }
        if let line = BackupNotice.sentence(notSaved: done.notSaved, of: receipt.items.count, leadNamesPhotos: false) { parts.append(line) }
        if note == nil {
            guard !parts.isEmpty else { return nil }
            note = Note(text: parts.removeFirst(), show: wrong > 0 ? [] : Array(stayed), isError: wrong > 0)
        }
        note?.rest += parts
        return note
    }

    /// nil when every photo has its own name again.
    static func renamedBack(_ receipt: FileOpReceipt, _ done: Undone) -> String? {
        guard receipt.kind == .move else { return nil }
        let renamed = receipt.items.compactMap { item -> (ImageGroup, URL)? in
            guard let to = done.newPlace(of: item.result.primary),
                  to.lastPathComponent != item.source.primary.lastPathComponent else { return nil }
            return (item.source, to)
        }
        guard let (group, to) = renamed.first else { return nil }
        guard renamed.count == 1 else { return "\(renamed.count) photos are back with new names, because their names were taken." }
        return "“\(FileNameFit.short(group.displayName))” is back in “\(to.deletingLastPathComponent().lastPathComponent)” as “\(FileNameFit.short(to.lastPathComponent))”, because its name was taken."
    }
}

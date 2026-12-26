//
//  KeptPhotosNotice.swift
//  ShrikeUI
//
//  When a Replace or its Undo is cut off, the old photo can be left only in
//  Shrike's backups. It is kept there until the user has said what to do with
//  it. This file holds what is said, as pure values: which photos ask, the
//  sentences, and what is told after putting them back.
//
//  The user's words are "kept photos" and "backups". The first thing said is
//  that the photo is safe.
//

import Foundation
import ShrikeCore
import ShrikeIO

/// One photo that exists only in the backups: its JPEG, RAW and sidecar are one.
struct KeptPhoto: Equatable, Sendable, Identifiable {
    /// The same for all files of one photo.
    let id: UUID
    /// One per file, for the backups; the shown file first.
    let files: [UUID]
    let name: String
    let hasRAW: Bool
    /// A sidecar on its own is a file, not a photo.
    let isPhoto: Bool
    let folder: URL
    let state: HeldPhoto.State
    let missingDisk: String?
    let since: Date
    /// Not replaced: Shrike moved it between two network disks, and it did not
    /// arrive. Its copy has a clock of its own, a day.
    var wasMoved = false

    /// "IMG_0042.jpg with its RAW file".
    var fullName: String { hasRAW ? name + " with its RAW file" : name }
    var folderText: String { RenameRecoveryNotice.folderText(folder) }
    var noun: String { isPhoto ? "photo" : "file" }

    /// One entry per photo, oldest first. The files of one photo have the same
    /// `photo`; names alone would mix two photos that had one name after the other.
    static func group(_ held: [HeldPhoto]) -> [KeptPhoto] {
        Dictionary(grouping: held, by: \.photo).map { id, files in
            let shown = ImageGrouping.group(files.map(\.url), options: .init(keepOrphanCompanions: true))
            let first = shown.first
            let name = first?.displayName ?? files[0].name
            let photoNames = HeldPhoto.photoNames(files.map(\.url))
            let state: HeldPhoto.State = files.contains { $0.state == .folderUnavailable } ? .folderUnavailable
                : files.contains { $0.state == .nameTaken && photoNames.contains($0.url) } ? .nameTaken : .missing
            let ordered = files.filter { $0.url == first?.primary } + files.filter { $0.url != first?.primary }
            return KeptPhoto(id: id, files: ordered.map(\.id), name: name,
                             hasRAW: first.map { $0.hasRAW && !$0.primaryIsRAW } ?? false,
                             isPhoto: files.contains { ImageFormat.isSupported($0.url) },
                             folder: files[0].folder, state: state,
                             missingDisk: files.lazy.compactMap(\.missingDisk).first, since: files.map(\.heldSince).min() ?? .distantPast,
                             wasMoved: files.contains(where: \.wasMoved))
        }.coldSorted { ($0.since, $0.name, $0.id.uuidString) < ($1.since, $1.name, $1.id.uuidString) }
    }
}

enum KeptPhotosNotice {

    enum Answer: Equatable, Sendable { case notNow, dontPutBack, putBack, keepNewOne, keepBoth }

    struct Question: Equatable, Sendable {
        struct Button: Equatable, Sendable {
            let title: String
            let answer: Answer
            /// Return fires it.
            let isDefault: Bool
        }
        let title: String
        let text: String
        /// Left to right.
        let buttons: [Button]
    }

    enum Notice: Equatable, Sendable { case one(KeptPhoto), list([KeptPhoto]) }

    // MARK: Who asks

    /// A photo that can't go back now asks once, and again when its state changes.
    static func toldKey(_ photo: KeptPhoto) -> String { photo.id.uuidString + "/unavailable" }

    /// nil: silence. When one photo asks, the notice is about all of them.
    /// `told` in, what is told after this notice out (photos no longer kept are dropped).
    static func make(_ photos: [KeptPhoto], told: Set<String>) -> (notice: Notice?, told: Set<String>) {
        let waiting = Set(photos.filter { $0.state == .folderUnavailable }.map(toldKey))
        let asks = photos.contains { $0.state != .folderUnavailable || !told.contains(toldKey($0)) }
        guard asks else { return (nil, told.intersection(waiting)) }
        return (photos.count == 1 ? .one(photos[0]) : .list(photos), waiting)
    }

    // MARK: One photo

    static let cause = "because a Replace or an Undo did not finish"

    static func question(_ photo: KeptPhoto, days: Int) -> Question {
        let name = "“\(FileNameFit.short(photo.name))”"
        let raw = photo.hasRAW ? " with its RAW file" : "", place = photo.folder.lastPathComponent
        switch photo.state {
        case .missing:
            return Question(
                title: "Your \(photo.noun) \(name)\(raw) is safe",
                text: photo.wasMoved
                    ? "Shrike moved it between two network disks, but it is not in “\(place)” now. Shrike kept a copy and can put it there."
                    : "It is not in “\(photo.folderText)” now, \(cause). Shrike kept a copy and can put it back.",
                buttons: [.init(title: "Not Now", answer: .notNow, isDefault: false), .init(title: "Don't Put Back…", answer: .dontPutBack, isDefault: false),
                          .init(title: "Put Back", answer: .putBack, isDefault: true)])
        case .nameTaken:
            return Question(
                title: "Your \(photo.wasMoved ? "" : "old ")\(photo.noun) \(name)\(raw) is safe",
                text: photo.wasMoved
                    ? "Shrike moved it between two network disks. The file with this name in “\(place)” is not the same: it was changed or replaced, or it did not arrive complete. "
                        + "Look at it first. If you keep only that one, Shrike deletes the copy\(photo.hasRAW ? " and its RAW file" : "") \(afterMove)."
                    : "A Replace or an Undo in “\(photo.folderText)” did not finish. A \(photo.noun) with this name is there now, probably the new one. "
                    + (days >= 0 ? "If you keep only the new one, Shrike deletes the old copy\(photo.hasRAW ? " and its RAW file" : "") \(after(days)), as after every Replace."
                        : "If you keep only the new one, the old copy \(photo.hasRAW ? "and its RAW file stay" : "stays") in the backups, as after every Replace."),
                // A key pressed without reading must neither delete later nor add a file.
                buttons: [.init(title: "Not Now", answer: .notNow, isDefault: true), .init(title: "Keep New One", answer: .keepNewOne, isDefault: false),
                          .init(title: "Keep Both", answer: .keepBoth, isDefault: false)])
        case .folderUnavailable:
            // Of a moved one nobody knows whether it is there.
            let so = photo.wasMoved ? "so Shrike can't check whether the \(photo.noun) arrived there after a move" : nil
            let why = photo.missingDisk.map {
                "The disk “\($0)” is not connected, \(so ?? "so the \(photo.noun) can't go back to it yet"). Shrike kept a copy. Connect the disk and open Shrike again."
            } ?? "The folder “\(place)” is not there now, \(so ?? "so the \(photo.noun) can't go back yet"). Shrike kept a copy. You find it in Settings, under Editing."
            return Question(title: "Your \(photo.noun) \(name)\(raw) is safe", text: why,
                            buttons: [.init(title: "OK", answer: .notNow, isDefault: true)])
        }
    }

    /// From when on a backup that nobody needs may go (`BackupStore.reap`).
    static func after(_ days: Int) -> String {
        days == 0 ? "at the next clean-up" : "after \(count(days)), or sooner when the backups need the space"
    }
    /// The copy of a moved photo has a clock of its own.
    static var afterMove: String { "after \(count(Int(BackupStore.safetyTime / 86_400)))" }
    private static func count(_ days: Int) -> String { days == 1 ? "1 day" : "\(days) days" }

    // MARK: The list

    static func listTitle(_ n: Int) -> String {
        n == 1 ? "1 photo is safe in Shrike's backups" : "\(n) photos are safe in Shrike's backups"
    }
    static func listText(_ photos: [KeptPhoto]) -> String {
        let moved = photos.filter(\.wasMoved).count, one = photos.count == 1
        let why = moved == 0 ? "A Replace or an Undo did not finish."
            : moved < photos.count ? "A Replace or an Undo did not finish, or Shrike is not sure that a photo arrived after a move."
            : "Shrike moved \(one ? "it" : "them") between two network disks and is not sure that \(one ? "it" : "they") arrived."
        return why + (one ? " Tick it to put it back." : " Tick the photos you want to put back.")
    }
    static func stateText(_ photo: KeptPhoto) -> String {
        switch photo.state {
        case .missing: return "Not in the folder now"
        case .nameTaken: return "Another photo has this name. It comes back with a number."
        case .folderUnavailable: return photo.missingDisk == nil ? "The folder is not there now" : "The disk is not connected"
        }
    }
    static func isTickedAtFirst(_ photo: KeptPhoto) -> Bool { photo.state == .missing }

    // MARK: Letting copies go

    static func release(_ photos: [KeptPhoto], days: Int) -> (title: String, text: String) {
        let moved = photos.filter(\.wasMoved).count
        let title = photos.count == 1 ? "Let Shrike delete the copy later?" : "Let Shrike delete \(photos.count) copies later?"
        if moved > 0 {
            // The copies of moved photos live for a day, whatever Settings says.
            let what = photos.count == 1 ? "the copy of “\(FileNameFit.short(photos[0].name))”" + (photos[0].hasRAW ? " with its RAW file" : "") : "these \(photos.count) copies"
            let others = days < 0 ? "The others stay in the backups. Shrike" : "It deletes the others \(after(days)). Shrike"
            return (title, (moved == photos.count
                ? "Shrike deletes \(what) \(afterMove) and no longer offers to put \(photos.count == 1 ? "it" : "them") back."
                : "Shrike deletes the copies of photos it moved between two network disks \(afterMove). \(others) no longer offers to put them back.")
                + " Photos in your folders are not changed.")
        }
        // The RAW goes with its photo.
        let copy = photos.first.map { "The copy of “\(FileNameFit.short($0.name))”" + ($0.hasRAW ? " with its RAW file" : "") } ?? ""
        guard days >= 0 else {   // backups are kept without an end
            return photos.count == 1
                ? ("Stop offering this copy?", "\(copy) then counts as a normal backup, and Shrike no longer offers to put it back. Photos in your folders are not changed.")
                : ("Stop offering \(photos.count) copies?", "These \(photos.count) copies then count as normal backups, and Shrike no longer offers to put them back. Photos in your folders are not changed.")
        }
        let after = "\(after(days)), and no longer offers to put"
        guard photos.count != 1 else {
            return (title,
                    "\(copy) then counts as a normal backup. Shrike deletes it \(after) it back. Photos in your folders are not changed.")
        }
        return (title,
                "These \(photos.count) copies then count as normal backups. Shrike deletes them \(after) them back. Photos in your folders are not changed.")
    }

    // MARK: After putting back

    enum Result: Equatable, Sendable {
        /// Its files, the shown one first.
        case back([URL])
        /// `reason`: a sentence, or nil.
        case stillKept(reason: String?)
        case gone
        /// Not in the backups any more, but in its folder.
        case there(URL)
    }

    /// `text`; whether it is an error; the files "Show in Finder" selects.
    static func told(_ results: [(photo: KeptPhoto, result: Result)]) -> (text: String, isError: Bool, show: [URL])? {
        guard let first = results.first else { return nil }
        var show: [URL] = [], renamed = 0, back = 0, kept = 0, gone = 0, there = 0
        var reasons = Set<String?>()
        for (photo, result) in results {
            switch result {
            case .back(let urls):
                back += 1
                show += urls.prefix(1)
                if urls.first?.lastPathComponent != photo.name { renamed += 1 }
            case .stillKept(let reason): kept += 1; reasons.insert(reason)
            case .gone: gone += 1
            case .there(let url): there += 1; show.append(url)
            }
        }
        let same = reasons.count == 1 ? reasons.first ?? nil : nil
        if results.count == 1 {
            let name = "“\(FileNameFit.short(first.photo.name))”"
            switch first.result {
            case .back(let urls):
                let now = urls.first?.lastPathComponent ?? first.photo.name
                return (now == first.photo.name ? "\(name) is back in “\(first.photo.folder.lastPathComponent)”."
                            : "\(name) is back as “\(FileNameFit.short(now))”, because its name was taken.", false, show)
            case .stillKept(let reason):
                return (join("\(name) is still safe in Shrike's backups, but it could not be put back.", reason), true, [])
            case .there:
                return ("\(name) is already in “\(first.photo.folder.lastPathComponent)”.", false, show)
            case .gone:
                return ("Couldn't put back \(name). This \(first.photo.noun) is not in Shrike's backups any more.", true, [])
            }
        }
        var parts: [String] = []
        /// "2 photos are", and only "2 are" once it was said of what.
        func many(_ n: Int) -> String { "\(n)\(parts.isEmpty ? n == 1 ? " photo" : " photos" : "") \(n == 1 ? "is" : "are")" }
        if back > 0 {
            parts.append(kept + gone + there == 0 ? "\(back) photos are back in their folders." : many(back) + " back.")
            if renamed > 0 {
                parts.append(renamed == 1 ? "\(back == 1 ? "It" : "1") has a new name, because its name was taken." : "\(renamed) have new names, because their names were taken.")
            }
        }
        if kept > 0 {
            parts.append(join("\(many(kept)) still safe in Shrike's backups, but could not be put back.", same))
        }
        if there > 0 { parts.append(many(there) + " already in \(there == 1 ? "its folder" : "their folders").") }
        if gone > 0 { parts.append(many(gone) + " not in Shrike's backups any more.") }
        return (parts.joined(separator: " "), kept + gone > 0, show)
    }

    private static func join(_ text: String, _ reason: String?) -> String { [text, reason].compactMap { $0 }.joined(separator: " ") }

    // MARK: Settings

    /// A moved photo whose disk is away is probably there.
    private static func isUnsure(_ photos: [KeptPhoto]) -> Bool { photos.contains { $0.wasMoved && $0.state == .folderUnavailable } }

    static func settingsLine(_ photos: [KeptPhoto]) -> String? {
        let n = photos.count, exist = isUnsure(photos) ? "may exist" : n == 1 ? "exists" : "exist"
        return n == 0 ? nil : "\(n) photo\(n == 1 ? "" : "s") \(exist) only in these backups."
    }
    /// The start of the "Delete all backups?" text.
    static func deleteAllLead(_ photos: [KeptPhoto]) -> String? {
        guard let line = settingsLine(photos) else { return nil }
        let one = photos.count == 1
        return line + " \(one ? "It" : "They") \(isUnsure(photos) ? "may" : "will") be gone for good. To put \(one ? "it" : "them") back first, choose Cancel and then Kept Photos…. "
    }
}

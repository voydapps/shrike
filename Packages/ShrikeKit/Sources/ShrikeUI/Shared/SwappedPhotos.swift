//
//  SwappedPhotos.swift
//  ShrikeUI
//
//  An Undo, a Redo, a Revert or a Replace puts another picture at a name.
//  That picture has its own stars and flag, so every window that lists the
//  name reads them again. A window told only about its own work would go on
//  showing, and with the next key press writing, the other picture's stars.
//

import Foundation
import ShrikeCore
import ShrikeEdit
import ShrikeIO

@MainActor
enum SwappedPhotos {
    static let notification = Notification.Name("shrike.swappedPhotos")
    private static let key = "urls"

    /// Call after the files are in place.
    static func announce(_ urls: [URL]) {
        guard !urls.isEmpty else { return }
        NotificationCenter.default.post(name: notification, object: nil, userInfo: [key: urls])
    }

    /// Photos that came to or left a name through a copy, a move or its undo.
    static func announce(_ receipt: FileOpReceipt) {
        announce(receipt.items.flatMap { [$0.source.primary, $0.result.primary] + $0.replaced.map(\.original) }
                 + receipt.notPutBack.map(\.original))
    }

    static func announce(_ result: BatchResult) {
        announce(result.items.flatMap { [$0.source.primary] + [$0.finalURL].compactMap { $0 } }
                 + result.replacedVictims.flatMap { $0.trashedGroups.map(\.primary) })
    }

    /// The listed photos that are among `swapped`, however they are spelled.
    @concurrent
    nonisolated static func matches(_ swapped: [URL], in listed: [BrowserItem]) async -> [URL] {
        let plain = Set(swapped.map(RealFile.plain))
        return listed.map { $0.url }.filter { plain.contains(RealFile.plain($0)) }
    }

    static func urls(_ notification: Notification) -> [URL] { notification.userInfo?[key] as? [URL] ?? [] }
}

/// The state of a photo's files, for a question that may stay open for a
/// while. Disk calls, so off the main thread.
enum SeenPhoto {
    /// Turns still on their way are written first: they are Shrike's own
    /// change, not another photo.
    /// `files`: the photos' own files, from `OrientationWrites.checkSeen`.
    @MainActor static func stamps(of groups: [ImageGroup], _ files: [URL: FileStamp]) async -> [PhotoStamp] {
        await OrientationWrites.finishTurns(of: groups.map(\.primary)).value
        return await Task.detached(priority: .userInitiated) { groups.map { PhotoStamp(of: $0, checked: files[$0.primary]) } }.value
    }
}

//
//  SlowWork.swift
//  ShrikeUI
//
//  File work that has no progress card of its own (Save, Revert, Rotate,
//  Trash, Rename and the undos) is over in a moment, so it shows nothing. But
//  only one file operation of the whole app touches files at a time: one disk
//  that hangs holds up all of them. After a few seconds this says what is
//  still going on, and then why, as far as it is known: a disk is named only
//  while the work of the app really stands still at one file.
//

import Foundation
import ShrikeIO

@MainActor
enum SlowWork {
    /// Tests shorten both.
    static var firstWord: Duration = .seconds(3)
    static var reason: Duration = .seconds(10)
    /// So long at one file is no longer the size of the photo.
    static var standstill: TimeInterval = 8

    /// `what`: "Saving “a.jpg”". Runs `work` and, while it takes long, shows a
    /// busy card on `host`, unless another task's progress is there.
    static func watch<T: Sendable>(_ what: String, on host: ToastHostView?, after: Duration? = nil, _ work: @MainActor () async throws -> T) async rethrows -> T {
        let card = Shown()
        card.begin(what, on: host, after: after ?? firstWord)
        defer { card.end(on: host) }
        return try await work()
    }

    static func why(_ status: FileWorkStatus?, now: Date = Date()) -> String {
        guard let status, now.timeIntervalSince(status.since) >= standstill else { return "This is taking longer than usual." }
        return status.disk.map { "The disk “\($0)” is slow to answer." } ?? "A disk is slow to answer."
    }

    /// The card, apart from `watch`: the compiler writes a generic function once
    /// for each type of result.
    @MainActor private final class Shown {
        private var ticket: ToastHostView.ProgressTicket?
        private var notice: Task<Void, Never>?

        func begin(_ what: String, on host: ToastHostView?, after: Duration) {
            notice = Task { @MainActor [weak host] in
                try? await Task.sleep(for: after)
                guard !Task.isCancelled, let host, host.content?.progress == nil else { return }
                self.ticket = host.showProgress(content(what + "…"))
                try? await Task.sleep(for: reason - after)
                var told = ""
                while !Task.isCancelled, let ticket = self.ticket {
                    let why = why(FileWorkStatus.current)
                    if why != told {
                        self.ticket = host.updateProgress(content(what + "… " + why), matching: ticket)
                        told = why
                    }
                    try? await Task.sleep(for: firstWord)   // the reason can change
                }
            }
        }

        func end(on host: ToastHostView?) {
            notice?.cancel()
            if let ticket { host?.dismissProgress(matching: ticket) }
        }
    }

    private static func content(_ text: String) -> ToastContent {
        var content = ToastContent(text)
        content.progress = 0
        content.progressIsIndeterminate = true
        return content
    }
}

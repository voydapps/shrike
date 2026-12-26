//
//  FileWorkGate.swift
//  ShrikeIO
//
//  One at a time: the steps that back up, remove, replace or put in place a user's file.
//
//  Every window, Batch and Undo has its own `FileOps`, so an actor alone does not keep two operations
//  apart: between the backup of an old photo and its removal, another window can put a new photo at that
//  name, and that one would be deleted without a backup.
//
//  There is ONE gate for the whole app, not one per folder: a folder can be reached through two paths
//  (two shares of one network disk) that nothing on this side can tell apart. All backups already run
//  one after the other in `BackupStore`, so little is lost. The price: while one disk hangs, the other
//  windows' file operations wait too.
//
//  Rules
//  -----
//  * Public entries take the gate. A function whose name ends in `UnderGate` needs it held already.
//    The gate can't be entered twice by one task (Debug builds stop there).
//  * Outside the gate: the question about a name clash, the long copy to a hidden name, progress.
//    Under it nothing waits for the main thread, a question or the reader of a progress stream, so
//    whoever holds it always comes to an end, and a waiting operation too.
//  * The rating store and the backup store are called under it, so neither may ever wait for it: the
//    rating store is in ShrikeCore, which does not know the gate, and the functions of `BackupStore`
//    itself never suspend; only its `nonisolated` entries take the gate, before they call it.
//  * Waiting does not end on cancel: like a group in flight, the operation finishes its step.
//  * Other apps don't know the gate. Every delete and replace therefore still compares the file with
//    the one it knows, with nothing awaited in between.
//

import Foundation
import os

/// What holds up the file operations at this moment. For the interface: when an operation has not started or not
/// ended after a few seconds, read this and say it, for example "Waiting for the disk “NAS”".
public struct FileWorkStatus: Sendable, Equatable {
    public enum Work: Sendable, Equatable {
        case copy, move, trash, putBack, delete, undo, rename, recovery, save, rotate, revert, restore, batch, batchUndo
        /// Listing or deleting backups.
        case backups
    }
    public let work: Work
    /// The file it is busy with.
    public let file: URL?
    /// The disk of that file, by its name in the path. nil: the Mac's own disk, or not known (the file is reached
    /// through a link). The disk itself is never asked: one that hangs would hang whoever asks.
    public let disk: String?
    /// Since when it is busy with this file. Seconds are normal for a big photo or a slow disk.
    public let since: Date
    /// Operations that wait for it.
    public let waiting: Int

    /// nil when no operation is changing files. Only reads a value: safe on the main thread, at any time.
    public static var current: FileWorkStatus? { FileWorkGate.shared.status }
}

package final class FileWorkGate: Sendable {

    package static let shared = FileWorkGate()

    private struct Now {
        let work: FileWorkStatus.Work
        var file: URL?
        var since = Date()
    }
    private struct State {
        var isHeld = false
        var holder: Int?
        /// Enters of the holder that were not free to enter (a missed case in a release build), so its
        /// first `leave` does not open the gate for others too early.
        var extra = 0
        var now = Now(work: .backups, file: nil)
        var waiting: [(task: Int?, now: Now, continuation: CheckedContinuation<Void, Never>)] = []
    }
    private let state = OSAllocatedUnfairLock(uncheckedState: State())

    package init() {}

    /// The holder turns to another file. Called before each step that a hanging disk can stop.
    package func nowAt(_ file: URL) {
        state.withLockUnchecked { state in
            guard state.isHeld, state.now.file != file else { return }
            state.now.file = file
            state.now.since = Date()
        }
    }

    package var status: FileWorkStatus? {
        state.withLockUnchecked { state in
            guard state.isHeld else { return nil }
            let parts = state.now.file?.pathComponents ?? []           // "/", "Volumes", "Disk", ...
            return FileWorkStatus(work: state.now.work, file: state.now.file,
                                  disk: parts.count >= 3 && parts[1] == "Volumes" ? parts[2] : nil,
                                  since: state.now.since, waiting: state.waiting.count)
        }
    }

    #if DEBUG
    /// Operations in the queue (tests).
    var waitingCount: Int { state.withLockUnchecked { $0.waiting.count } }
    #endif

    /// Waits for the turn, first come, first served. Always followed by `defer { gate.leave() }`.
    package func enter(_ work: FileWorkStatus.Work, at file: URL? = nil) async {
        let task = withUnsafeCurrentTask { $0?.hashValue }
        await withCheckedContinuation { continuation in
            let (entered, twice) = state.withLockUnchecked { state -> (Bool, Bool) in
                if state.isHeld {
                    if task != nil, state.holder == task {
                        state.extra += 1
                        return (false, true)
                    }
                    state.waiting.append((task, Now(work: work, file: file), continuation))
                    return (false, false)
                }
                state.isHeld = true
                state.holder = task
                state.now = Now(work: work, file: file)
                return (true, false)
            }
            // In a release build a missed case must not stop every file operation for good.
            assert(!twice, "FileWorkGate entered twice by one task: call the …UnderGate function")
            if entered || twice { continuation.resume() }
        }
    }

    package func leave() {
        let next = state.withLockUnchecked { state -> CheckedContinuation<Void, Never>? in
            if state.extra > 0 {
                state.extra -= 1
                return nil
            }
            guard !state.waiting.isEmpty else {
                state.isHeld = false
                state.holder = nil
                return nil
            }
            let (task, now, continuation) = state.waiting.removeFirst()
            state.holder = task
            state.now = Now(work: now.work, file: now.file)         // from now on, not since it began to wait
            return continuation
        }
        next?.resume()
    }
}

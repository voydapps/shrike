//
//  BackupCleanUp.swift
//  ShrikeUI
//
//  Looks after the safety copies of moved photos, after launch and then once a
//  day while the app is open: is the photo at its new place? What happens then
//  is `FileOps.settleSafetyCopies`. Older backups are not touched here: only
//  the first backup of a session cleans them up (`BackupStore.reap`). It starts
//  only while no file operation runs, so nobody waits for it.
//

import Foundation
import ShrikeCore
import ShrikeIO

enum BackupCleanUp {

    /// Ends with the app. Call it off the main thread, after the launch notices
    /// have read what is kept. Never under tests: they call `round`.
    @concurrent
    static func everyDay(_ ops: FileOps) async {
        guard !ShrikeDataPaths.isRunningTests else { return }
        await every(.seconds(86_400)) { await round(ops) }
    }

    /// The clock goes on while the Mac sleeps, so a day is a day.
    static func every(_ day: Duration, _ round: @Sendable () async -> Void) async {
        while !Task.isCancelled {
            await round()
            try? await Task.sleep(for: day)
        }
    }

    static func round(_ ops: FileOps, pause: Duration = .seconds(30)) async {
        while FileWorkStatus.current != nil {
            try? await Task.sleep(for: pause)
            if Task.isCancelled { return }
        }
        await ops.settleSafetyCopies()
    }
}

//
//  EditingTab.swift
//  ShrikeUI
//
//  Settings › Editing: save quality, metadata, how long
//  originals are kept, and the rotation note.
//

import SwiftUI
import AppKit
import ShrikeCore
import ShrikeIO

struct EditingTab: View {

    @EnvironmentObject private var store: PreferencesStore

    /// Nil in tests and previews: the size line reads "—" and Show in
    /// Finder is disabled.
    let backupStore: BackupStore?

    static let retentionOptions: [Int] = [7, 30, 90]

    @State private var backupBytes: Int64?
    /// Part of `backupBytes`: copies of moved photos that go by themselves.
    @State private var safetyBytes: Int64 = 0
    @State private var backupOverCap = false
    /// The storage limit; read when the tab is built.
    private var backupLimit: Int64 { Prefs.backupMaxBytes }
    @State private var isDeleting = false
    /// Photos that exist only in the backups; empty until it is known.
    @State private var keptPhotos: [KeptPhoto] = []

    /// The confirmation for "Delete All Backups…". Cancel is the default: Return
    /// and Esc keep the backups. Only Shrike's own backup copies go, never the photos.
    struct DeleteAllCopy: Equatable {
        let message: String
        let information: String
        let deleteTitle: String
        init(bytes: Int64, kept: [KeptPhoto] = []) {
            let size = PreferencesByteFormat.string(fromBytes: bytes)
            message = "Delete all backups?"
            information = (KeptPhotosNotice.deleteAllLead(kept) ?? "") + "This frees \(size). Your \(kept.isEmpty ? "" : "other ")photos are not changed. After this, Revert to Original and Undo can no longer bring back earlier versions of photos you edited. You can't undo this."
            deleteTitle = "Delete All Backups"
        }
    }

    var body: some View {
        Form {
            Section {
                QualityRow(title: "JPEG quality", value: store.editJPEGQuality)
                QualityRow(title: "HEIC quality", value: store.editHEICQuality)
                Toggle("Keep metadata when saving", isOn: store.editPreserveEXIFOnSave)
                Toggle("Remove location when saving", isOn: store.editStripGPSOnSave)
                Text("Some edits use 8-bit color. If that would lose detail, use Save Copy… to keep the original.")
                    .font(.system(size: ChromeTypography.size(12))).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            } header: {
                Text("Saving").font(.headline)
            }

            Section {
                Picker("Keep older backups for", selection: store.backupRetentionDays) {
                    ForEach(SettingsChoices.including(store.backupRetentionDays.wrappedValue,
                                                      in: Self.retentionOptions), id: \.self) { days in
                        Text(verbatim: "\(days) days").tag(days)
                    }
                }
                Text(Self.helpText(limit: backupLimit))
                    .font(.system(size: ChromeTypography.size(12))).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                HStack {
                    Text(Self.usageLine(bytes: backupBytes.map { $0 - safetyBytes }, limit: backupLimit))
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("Show in Finder") { showInFinder() }
                        .disabled(backupStore == nil)
                        .padding(.trailing, 8)   // with the stack's 8: a 16 pt gap
                    Button("Delete All Backups…", role: .destructive) { confirmDeleteAll() }
                        .foregroundStyle(.red)
                        .disabled(backupStore == nil || (backupBytes ?? 0) == 0 || isDeleting)
                }
                if let line = Self.safetyLine(bytes: safetyBytes) {
                    Text(verbatim: line).foregroundStyle(.secondary)
                }
                if let line = KeptPhotosNotice.settingsLine(keptPhotos) {
                    HStack {
                        Text(verbatim: line)
                        Spacer()
                        Button("Kept Photos…") { openKeptPhotos() }
                    }
                }
                if backupOverCap, let line = Self.overLimitLine(limit: backupLimit) {
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(Color(nsColor: .systemOrange))
                            .accessibilityHidden(true)
                        Text(line)
                            .fixedSize(horizontal: false, vertical: true)
                            .textSelection(.enabled)
                    }
                    .font(.system(size: ChromeTypography.size(12)))
                }
            } header: {
                Text("Backups").font(.headline)
            }

            Section {
                Text("JPEG, HEIC, TIFF and PNG rotate without quality loss. Other file types rotate for viewing only.")
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            } header: {
                Text("Rotation").font(.headline)
            }
        }
        .formStyle(.grouped)
        .task {
            // Size computed when the tab opens, off the main thread (the
            // store is an actor).
            guard let backupStore else { return }
            show(await backupStore.usage())
            // Waits for a running copy, so it may come later.
            keptPhotos = await Self.readKept(backupStore)
        }
        .preferencesResetFooter("Reset Editing to Defaults", tab: .editing)
    }

    /// All of one read, or the "Over the … limit" line stays.
    private func show(_ usage: BackupUsage) {
        backupBytes = usage.usedBytes
        safetyBytes = usage.safetyCopyBytes
        backupOverCap = usage.isOverCap
    }

    /// They do not count for the limit, so they are told apart. Copies of photos that did not arrive are in it, too.
    static func safetyLine(bytes: Int64) -> String? {
        bytes > 0 ? "Safety copies of moved photos use \(PreferencesByteFormat.string(fromBytes: bytes)) more. Shrike keeps each one until it is sure that the photo arrived, or until you decide about it." : nil
    }

    /// "Backups use 111 MB of 10 GB."; no limit set: the old line.
    static func usageLine(bytes: Int64?, limit: Int64) -> String {
        let used = bytes.map { PreferencesByteFormat.string(fromBytes: $0) } ?? "—"
        guard limit > 0 else { return "Backups use \(used)." }
        return "Backups use \(used) of \(PreferencesByteFormat.string(fromBytes: limit))."
    }

    static func helpText(limit: Int64) -> String {
        let lead = "The original backup is kept while the original file remains at its recorded location, or while its disk is not connected. Older versions and backups of deleted files can go after this period"
        let cap = limit > 0 ? ", or when backups use more than \(PreferencesByteFormat.string(fromBytes: limit))" : ""
        return lead + cap + ". Shrike removes them the first time it makes a backup after it is opened."
    }

    /// Shown when the store is over its limit (also before a clean-up has run, and it can stay there: originals of photos that still exist are kept).
    static func overLimitLine(limit: Int64) -> String? {
        guard limit > 0 else { return nil }
        return "Over the \(PreferencesByteFormat.string(fromBytes: limit)) limit. Shrike removes what it can the first time it makes a backup after it is opened. It keeps the backups of photos that still exist."
    }

    private static func readKept(_ store: BackupStore) async -> [KeptPhoto] { KeptPhoto.group(await store.heldPhotos()) }

    private func openKeptPhotos() {
        guard let backupStore else { return }
        KeptPhotosPresenter.openList(on: NSApp?.keyWindow, store: backupStore, ratings: WindowCoordinator.shared.services?.metadataStore) {
            Task { @MainActor in
                keptPhotos = await Self.readKept(backupStore)
                show(await backupStore.usage())
            }
        }
    }

    private func confirmDeleteAll() {
        guard let backupStore, let bytes = backupBytes, bytes > 0 else { return }
        isDeleting = true
        Task { @MainActor in
            // Counted now, not taken from the row: these copies go for good.
            keptPhotos = await Self.readKept(backupStore)
            let copy = DeleteAllCopy(bytes: bytes, kept: keptPhotos)
            let choice = await ShrikeAlert.run(
                message: copy.message, information: copy.information,
                buttons: [ShrikeAlert.Button(copy.deleteTitle, role: .destructive), .safeCancel()],
                on: NSApp?.keyWindow)
            if choice == 0 {
                _ = await backupStore.deleteAll()
                show(await backupStore.usage())
                keptPhotos = await Self.readKept(backupStore)
            }
            isDeleting = false
        }
    }

    private func showInFinder() {
        guard let root = backupStore?.root else { return }
        if FileManager.default.fileExists(atPath: root.path) {
            NSWorkspace.shared.activateFileViewerSelecting([root])
        } else {
            NSWorkspace.shared.activateFileViewerSelecting([root.deletingLastPathComponent()])
        }
    }
}

/// Slider 60–100, step 1, with a value field.
private struct QualityRow: View {
    let title: String
    let value: Binding<Int>

    var body: some View {
        LabeledContent(title) {
            HStack(spacing: 8) {
                Slider(
                    value: Binding(get: { Double(value.wrappedValue) },
                                   set: { value.wrappedValue = Int($0.rounded()) }),
                    in: 60...100, step: 1
                )
                .accessibilityLabel(title)
                // A read-out, not a field. A text field took
                // the first focus and showed its number selected.
                Text(verbatim: "\(value.wrappedValue)")
                    .monospacedDigit()
                    .frame(width: 44, alignment: .trailing)
                    .accessibilityLabel("\(title) value")
            }
        }
    }
}

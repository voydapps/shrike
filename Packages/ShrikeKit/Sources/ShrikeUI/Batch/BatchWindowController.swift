//
//  BatchWindowController.swift
//  ShrikeUI
//
//  The Batch window. One window, made on first use; a second
//  Photo ▸ Batch… (⌥⌘B) adds items to it. 880 × 600–760 pt, min 760 × 520,
//  titled "Batch" with the subtitle "42 photos". No toolbar.
//
//  Closing while a batch runs asks "Stop the batch?". Keep Running (the
//  default) hides the window and shows the percent on the Dock icon; at
//  the end the badge clears, the Dock icon bounces once and the window
//  comes back (not key) with the Done view. An in-place rename or rotate
//  registers one undo on the window that opened the batch.
//
//  Files the batch writes are not hidden from the folder watchers
//  (`FileOps(watchers: nil)`), so open Browser and viewer windows list
//  the renamed and new files by themselves.
//

import AppKit
import Combine
import SwiftUI
import UniformTypeIdentifiers
import ShrikeCore
import ShrikeEdit
import ShrikeIO

@MainActor
public final class BatchWindowController: NSWindowController, NSWindowDelegate {

    /// The open Batch window, if any.
    public private(set) static var current: BatchWindowController?
    #if DEBUG
    static func setCurrentForTesting(_ controller: BatchWindowController?) { current = controller }
    #endif

    /// Tests set this to false: the window is built but never shown.
    static var presentsWindows = true

    public static let contentSize = NSSize(width: 880, height: 600)
    public static let minContentSize = NSSize(width: 760, height: 520)
    /// The first height fits the form, up to 90 % of the screen.
    static let screenShare: CGFloat = 0.9

    static let fittedFloor: CGFloat = 600
    static let fittedCeiling: CGFloat = 760

    /// The form's controls (the preview list counts at its smallest) plus the
    /// window's other parts, between 600 pt and min(760 pt, 90 % of the
    /// visible screen height); never below the 520 pt minimum.
    static func fittedHeight(content: CGFloat, chrome: CGFloat, visibleScreenHeight: CGFloat) -> CGFloat {
        let cap = min(fittedCeiling, visibleScreenHeight * screenShare)
        return max(min(max(content + chrome, fittedFloor), cap), minContentSize.height)
    }

    public enum Copy {
        public static let stopAlert = "Stop the batch?"
        public static let stop = "Stop"
        public static let keepRunning = "Keep Running"
        public static let undoFailed = "Couldn't undo — some files were moved or renamed since the batch."
        public static let savePresetTitle = "Save preset"
        public static let savePresetInfo = "Name the preset. A saved preset with the same name is replaced."
        public static let presetFailed = "Shrike couldn't save the preset."
        public static let logCopied = "Batch log copied"
        /// "Delete the preset “Night JPEGs”?"
        public static func deletePresetTitle(_ name: String) -> String { "Delete the preset “\(name)”?" }
        public static let deletePresetInfo = "You can't undo this action."
        public static func builtIn(_ name: String) -> String {
            "“\(name)” is a built-in preset. Choose another name."
        }
    }

    public let model: BatchModel
    private let inserter = BatchTokenInserter()
    private var subs: Set<AnyCancellable> = []

    /// The window that opened the batch: it gets the undo.
    private(set) weak var launcher: NSWindow?
    private var launcherToast: (@MainActor @Sendable (ToastContent) -> Void)?

    /// Keep Running hid the window; the Dock badge shows the percent.
    public private(set) var isHiddenWhileRunning = false
    private var closeWhenStopped = false
    private var isAskingToStop = false
    private var didFirstFit = false
    /// The user resized the window: the form no longer moves it.
    private(set) var resizedByHand = false

    // MARK: Seams (tests replace them)

    /// Answers the "Stop the batch?" alert: 0 = Stop, 1 = Keep Running.
    var closeAlertResponder: ((_ message: String, _ information: String) -> Int?)?
    /// Answers the Save Preset name sheet; nil = Cancel.
    var presetNameResponder: (() -> String?)?
    /// Answers "Delete the preset “Name”?": true = Delete.
    var deletePresetResponder: ((String) -> Bool)?
    /// Answers "Change N original photos?": true = Change Original(s).
    var changeOriginalsResponder: ((_ title: String, _ information: String) -> Bool)?
    var dockBadge: (String?) -> Void = { NSApplication.shared.dockTile.badgeLabel = $0 }
    var requestAttention: () -> Void = { _ = NSApplication.shared.requestUserAttention(.informationalRequest) }
    var announce: (String) -> Void
    var revealInFinder: ([URL]) -> Void = { NSWorkspace.shared.activateFileViewerSelecting($0) }
    var openInShrike: ([URL]) -> Void = { WindowCoordinator.shared.openFolders($0) }
    var pasteboard: NSPasteboard = .general
    let toastHost = ToastHostView(placement: .browser)

    // MARK: Opening

    /// Opens the Batch window with `groups` (or adds them to the open
    /// one). `renameOn` (F2 with several items) starts with Rename on.
    @discardableResult
    public static func open(
        groups: [ImageGroup],
        services: ShrikeServices,
        launcher: NSWindow?,
        renameOn: Bool = false,
        originScope: String? = nil,
        toast: (@MainActor @Sendable (ToastContent) -> Void)? = nil
    ) -> BatchWindowController {
        // While "Change N original photos?" is up, nothing joins the queue
        // and Undo stays on the window that asked; the window just comes forward.
        if let open = current, open.model.isConfirming { open.present(); return open }
        let isNew = current == nil
        let controller = current ?? BatchWindowController(model: BatchModel(runner: makeRunner(services)))
        current = controller
        controller.launcher = launcher
        controller.launcherToast = toast
        let replacesQueue = isNew || controller.model.phase == .done || controller.model.queue.isEmpty
        controller.receive(groups, renameOn: renameOn, isNew: isNew)
        if replacesQueue, let originScope, controller.model.phase == .form, !controller.model.reviewingRemaining { controller.model.setOriginScope(originScope) }
        controller.present()
        return controller
    }

    /// The runner for the app's services. The batch's own writes stay
    /// visible to folder watchers so open windows refresh.
    static func makeRunner(_ services: ShrikeServices) -> BatchRunner {
        let backups = services.backupStore ?? .shared
        let ops = FileOps(metadata: services.metadataStore, backups: services.backupStore, watchers: nil)
        return BatchRunner(fileOps: ops, backups: backups, metadata: services.metadataStore)
    }

    init(model: BatchModel, launcher: NSWindow? = nil) {
        self.model = model
        let window = BatchWindow(
            contentRect: NSRect(origin: .zero, size: Self.contentSize),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: true)
        window.contentMinSize = Self.minContentSize
        window.isReleasedWhenClosed = false
        window.tabbingMode = .disallowed
        window.title = model.title
        window.subtitle = model.subtitle
        window.center()
        announce = { text in
            NSAccessibility.post(element: NSApplication.shared, notification: .announcementRequested,
                                 userInfo: [.announcement: text,
                                            .priority: NSAccessibilityPriorityLevel.high.rawValue])
        }
        super.init(window: window)
        // `Change Original(s)` starts the run inside the sheet's completion, so
        // from that moment the batch is `.running` for the quit plan (⌘Q right
        // after the click asks the work question).
        model.confirmChangeOriginals = { [weak self] title, information in
            if let responder = self?.changeOriginalsResponder {
                let ok = responder(title, information)
                if ok { self?.model.startConfirmedRun() }
                return ok
            }
            return await withCheckedContinuation { continuation in
                ShrikeAlert.begin(
                    message: title, information: information,
                    buttons: [ShrikeAlert.Button(self?.model.confirmButtonTitle ?? BatchModel.ConfirmCopy.confirm(2), role: .destructive), .safeCancel()],
                    on: self?.window
                ) { choice in
                    if choice == 0 { self?.model.startConfirmedRun() }
                    continuation.resume(returning: choice == 0)
                }
            }
        }
        self.launcher = launcher
        window.delegate = self
        window.escapeHandler = { [weak self] in self?.escapePressed() }
        window.batchUndoName = { [weak self] in
            // Only the Done screen: in the form (Review Remaining) ⌘Z is the fields' text undo.
            guard let self, self.model.phase == .done, self.canUndoBatch else { return nil }
            return self.model.undoActionName
        }
        window.undoBatch = { [weak self] in self?.undoBatch() }

        // One accent, the system's.
        let contentRoot = NSView(frame: NSRect(origin: .zero, size: Self.contentSize))
        contentRoot.autoresizingMask = [.width, .height]
        window.contentView = contentRoot

        // The system accent, no tint.
        let host = NSHostingView(rootView: BatchRootView(model: model, actions: makeActions(), inserter: inserter))
        host.frame = contentRoot.bounds
        host.autoresizingMask = [.width, .height]
        host.sizingOptions = []
        contentRoot.addSubview(host)
        // Keep the toast outside SwiftUI's compositing tree and above the
        // hosted Batch view, so a visible confirmation is actually painted.
        toastHost.install(in: contentRoot)
        window.setContentSize(Self.contentSize)

        model.$queue
            .sink { [weak window] queue in window?.subtitle = BatchModel.Copy.subtitle(queue.count) }
            .store(in: &subs)
        model.onProgress = { [weak self] done, total in self?.progressed(done, total) }
        model.onFinished = { [weak self] result, _ in self?.runFinished(result) }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) not supported") }

    private func receive(_ groups: [ImageGroup], renameOn: Bool, isNew: Bool) {
        guard !model.reviewingRemaining else { return }
        switch model.phase {
        case .form:
            if renameOn {
                if isNew, let byDate = BatchPresetStore.builtIns.first(where: { $0.renameTemplate != nil }) {
                    model.apply(byDate)
                } else {
                    model.form.renameOn = true
                }
            }
            model.add(groups)
        case .running:
            // A running batch can't take new items; the window comes up.
            break
        case .done:
            model.resetToForm()
            model.replaceQueue(with: groups)
            if renameOn { model.form.renameOn = true }
        }
    }

    private func present() {
        if isHiddenWhileRunning {
            isHiddenWhileRunning = false
            dockBadge(nil)
        }
        guard Self.presentsWindows else { return }
        showWindow(nil)
        window?.makeKeyAndOrderFront(nil)
    }

    private func makeActions() -> BatchViewActions {
        var a = BatchViewActions()
        a.addItems = { [weak self] in self?.chooseItems() }
        a.chooseOutput = { [weak self] in self?.chooseOutputFolder() }
        a.savePreset = { [weak self] in self?.savePreset() }
        a.formMeasured = { [weak self] content, viewport in self?.formMeasured(content: content, viewport: viewport) }
        a.deletePreset = { [weak self] name in self?.deletePreset(name) }
        a.cancel = { [weak self] in self?.close() }
        a.copyLog = { [weak self] in self?.copyLog() }
        a.showInFinder = { [weak self] in self?.showInFinder() }
        a.openInShrike = { [weak self] in self?.openResultInShrike() }
        a.done = { [weak self] in self?.close() }
        a.undoBatch = { [weak self] in self?.undoBatch() }
        a.canUndoBatch = { [weak self] in self?.canUndoBatch ?? false }
        return a
    }

    // MARK: Closing

    public func windowShouldClose(_ sender: NSWindow) -> Bool {
        guard model.phase == .running else { return true }
        askStopOrKeepRunning()
        return false
    }

    /// A photo skipped as unreadable may have been repaired in another app:
    /// read it again when the user comes back, so Run can turn on.
    public func windowDidEndLiveResize(_ notification: Notification) { resizedByHand = true }

    /// The first measure sets the height; later the window only
    /// grows to a longer form, and never after the user resized it. Width
    /// stays; the top edge stays put and the window stays on the screen.
    /// The two heights come in separate callbacks, also while a resize lays
    /// the form out again, so the fit runs once on the next turn with the
    /// latest pair (a pair read mid-layout gave a wrong chrome height).
    func formMeasured(content: CGFloat, viewport: CGFloat) {
        lastMeasure = (content, viewport)
        guard fitTask == nil, !resizedByHand else { return }
        fitTask = Task { @MainActor [weak self] in
            self?.fitTask = nil
            self?.fitToForm()
        }
    }

    private var lastMeasure: (content: CGFloat, viewport: CGFloat) = (0, 0)
    /// The scheduled fit (tests await it).
    private(set) var fitTask: Task<Void, Never>?

    private func fitToForm() {
        let (content, viewport) = lastMeasure
        guard let window, let view = window.contentView, content > 0, viewport > 0, !resizedByHand else { return }
        let current = view.bounds.height
        let visible = (window.screen ?? NSScreen.main)?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let target = Self.fittedHeight(content: content, chrome: current - viewport, visibleScreenHeight: visible.height)
        defer { didFirstFit = true }
        guard abs(target - current) >= 1, !didFirstFit || target > current else { return }
        // By the difference: the toolbar is not in `frameRect(forContentRect:)`.
        var frame = window.frame
        frame.size.height += target - current
        frame.origin.y = max(window.frame.maxY - frame.height, visible.minY)
        window.setFrame(frame, display: window.isVisible)
    }

    public func windowDidBecomeKey(_ notification: Notification) {
        model.refreshSkippedPhotos()
    }

    public func windowWillClose(_ notification: Notification) {
        model.forgetDroppedDuplicates()
        if isHiddenWhileRunning { dockBadge(nil) }
        isHiddenWhileRunning = false
        if Self.current === self { Self.current = nil }
    }

    /// Esc: Cancel / close when not running.
    func escapePressed() {
        guard model.phase != .running else { return }
        close()
    }

    /// Stop left, Keep Running right and default (the safe choice).
    static let stopAlertButtons = [ShrikeAlert.Button(Copy.stop), ShrikeAlert.Button(Copy.keepRunning, role: .default)]

    /// "Stop the batch?" — Stop · Keep Running (default).
    func askStopOrKeepRunning() {
        guard !isAskingToStop else { return }
        isAskingToStop = true
        let info = BatchModel.Copy.stopAlertInfo
        Task { @MainActor [weak self] in
            guard let self else { return }
            let choice: Int?
            if let responder = self.closeAlertResponder {
                choice = responder(Copy.stopAlert, info)
            } else {
                choice = await ShrikeAlert.run(
                    message: Copy.stopAlert, information: info,
                    buttons: Self.stopAlertButtons, on: self.window)
            }
            self.isAskingToStop = false
            guard self.model.phase == .running else {
                // The run ended while the alert was up.
                if choice == 0 { self.close() }
                return
            }
            if choice == 0 {
                self.closeWhenStopped = true
                self.model.stop()
            } else {
                self.keepRunningHidden()
            }
        }
    }

    private func keepRunningHidden() {
        isHiddenWhileRunning = true
        window?.orderOut(nil)
        progressed(model.completed, model.total)
    }

    // MARK: Progress and end

    /// "40%" on the Dock icon while the window is hidden.
    static func badge(completed: Int, total: Int) -> String {
        let percent = total > 0 ? Int((Double(completed) / Double(total) * 100).rounded(.down)) : 0
        return "\(percent)%"
    }

    private func progressed(_ completed: Int, _ total: Int) {
        guard isHiddenWhileRunning else { return }
        dockBadge(Self.badge(completed: completed, total: total))
    }

    private func runFinished(_ result: BatchResult?) {
        if result != nil {
            registerUndo()
            announce(model.summary)
        }
        if isHiddenWhileRunning {
            isHiddenWhileRunning = false
            dockBadge(nil)
            if !closeWhenStopped {
                requestAttention()
                if Self.presentsWindows { window?.orderFront(nil) }
            }
        }
        if closeWhenStopped {
            closeWhenStopped = false
            close()
        }
    }

    /// One undo on the launching window (in-place rename / rotate).
    private func registerUndo() {
        guard let name = model.undoActionName, let result = model.result,
              let launcher, let undo = launcher.undoManager else { return }
        let runner = model.runner
        let toast = launcherToast
        let model = self.model
        let gate = UndoOnce()
        undoOnce = gate
        // The gate is the undo's own target (the handler keeps it alive), so
        // Undo Batch can drop exactly this registration and no other undo of
        // the launching window.
        undo.registerUndo(withTarget: gate) { [gate] _ in
            MainActor.assumeIsolated {
                guard gate.take() else { return }
                BatchUndo.run(runner: runner, result: result, toast: toast) { model.markUndone() }
            }
        }
        undo.setActionName(name)
    }

    /// Lets the Done screen's Actions ▸ Undo Batch and Edit ▸ Undo share one undo:
    /// whichever comes first runs it, the other does nothing.
    private final class UndoOnce {
        private var used = false
        func take() -> Bool { defer { used = true }; return !used }
        var isAvailable: Bool { !used }
    }
    private var undoOnce: UndoOnce?

    var canUndoBatch: Bool { model.undoActionName != nil && undoOnce?.isAvailable == true }

    /// Done screen, Actions ▸ Undo Batch.
    func undoBatch() {
        guard canUndoBatch, let result = model.result, let gate = undoOnce, gate.take() else { return }
        // Edit > Undo would otherwise still offer this batch.
        launcher?.undoManager?.removeAllActions(withTarget: gate)
        BatchUndo.run(runner: model.runner, result: result, toast: launcherToast) { [model] in model.markUndone() }
    }

    // MARK: Done view actions

    func copyLog() {
        pasteboard.clearContents()
        guard pasteboard.setString(model.logText, forType: .string) else { return }
        toastHost.show(ToastContent(Copy.logCopied))
    }

    func showInFinder() {
        let urls = model.doneURLs
        guard !urls.isEmpty else { return }
        revealInFinder(urls)
    }

    func openResultInShrike() {
        let folders = model.doneFolders
        guard !folders.isEmpty else { return }
        openInShrike(folders)
    }

    // MARK: Panels

    private func chooseItems() {
        guard let window else { return }
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        panel.allowedContentTypes = [.image, .folder]
        panel.prompt = "Add"
        panel.message = "Choose photos or folders to add to the batch."
        panel.beginSheetModal(for: window) { [weak self] response in
            guard response == .OK else { return }
            let urls = panel.urls
            Task { @MainActor [weak self] in
                let groups = await Self.groups(for: urls)
                self?.model.add(groups)
            }
        }
    }

    /// Chosen files and folders as groups (off main).
    @concurrent
    nonisolated static func groups(for urls: [URL]) async -> [ImageGroup] {
        var files: [URL] = []
        var groups: [ImageGroup] = []
        for url in urls {
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) else { continue }
            if isDirectory.boolValue {
                groups += (try? await FolderScanner.imageGroups(in: url)) ?? []
            } else {
                files.append(url)
            }
        }
        return groups + ImageGrouping.group(files, options: ImageGroupingPreference.options)
    }

    private func chooseOutputFolder() {
        guard let window else { return }
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = "Choose"
        panel.message = "Choose the folder for the new files."
        if let current = model.outputFolder?.deletingLastPathComponent() { panel.directoryURL = current }
        panel.beginSheetModal(for: window) { [weak self] response in
            guard response == .OK, let url = panel.url else { return }
            MainActor.assumeIsolated { self?.model.form.outputFolder = url }
        }
    }

    func savePreset() {
        if let responder = presetNameResponder {
            if let name = responder() { store(presetNamed: name) }
            return
        }
        guard let window else { return }
        let alert = ShrikeAlert.make(message: Copy.savePresetTitle, information: Copy.savePresetInfo,
                                    style: .informational,
                                    buttons: [.cancel(), ShrikeAlert.Button("Save", role: .default)])
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 22))
        field.placeholderString = "Preset name"
        field.setAccessibilityLabel("Preset name")
        alert.accessoryView = field
        alert.window.initialFirstResponder = field
        alert.beginSheetModal(for: window) { [weak self] response in
            guard ShrikeAlert.index(of: response, buttonCount: 2) == 1 else { return }
            MainActor.assumeIsolated { self?.store(presetNamed: field.stringValue) }
        }
    }

    private func store(presetNamed name: String) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                try await self.model.savePreset(named: name)
            } catch {
                let info: String?
                switch error as? BatchPresetError {
                case .builtInName(let n)?: info = Copy.builtIn(n)
                case .emptyName?: info = "Enter a name."
                default: info = nil
                }
                if self.presetNameResponder != nil { return }
                _ = await ShrikeAlert.run(message: Copy.presetFailed, information: info,
                                         buttons: [ShrikeAlert.Button("OK", role: .default)], on: self.window)
            }
        }
    }

    /// Presets ▸ Delete “Name”: asks first, as a sheet on this window.
    func deletePreset(_ name: String) {
        if let responder = deletePresetResponder {
            if responder(Copy.deletePresetTitle(name)) { removePreset(named: name) }
            return
        }
        guard let window else { return }
        let alert = ShrikeAlert.make(message: Copy.deletePresetTitle(name), information: Copy.deletePresetInfo,
                                    buttons: [ShrikeAlert.Button("Delete", role: .destructive), .cancel()])
        alert.beginSheetModal(for: window) { [weak self] response in
            guard ShrikeAlert.index(of: response, buttonCount: 2) == 0 else { return }
            MainActor.assumeIsolated { self?.removePreset(named: name) }
        }
    }

    private func removePreset(named name: String) {
        Task { @MainActor [weak self] in
            try? await self?.model.deletePreset(named: name)
        }
    }
}

/// The Batch window: Esc closes it when no batch runs.
final class BatchWindow: NSWindow {
    var escapeHandler: (() -> Void)?
    /// The batch's undo lives on the launching window; while the Done screen
    /// offers Undo Batch, Edit > Undo here runs that same undo (once).
    var batchUndoName: (() -> String?)?
    var undoBatch: (() -> Void)?

    /// While a field is edited its typing undo lives on the field editor's
    /// undo manager (the SwiftUI host's, not the window's).
    private var textUndoManager: UndoManager? { BatchFieldKeys.editor(in: self)?.undoManager ?? undoManager }

    @objc func undo(_ sender: Any?) {
        if batchUndoName?() != nil { undoBatch?() } else if let editor = BatchFieldKeys.editor(in: self) {
            editor.undoManager?.undo()
            // The text undo tells nobody: the field (and so the form) would keep the undone text.
            editor.didChangeText()
        } else {
            undoManager?.undo()
        }
    }

    override func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        guard menuItem.action == #selector(undo(_:)) else { return super.validateMenuItem(menuItem) }
        let undo = batchUndoName?() != nil ? undoManager : textUndoManager
        if let name = batchUndoName?() {
            menuItem.title = undo?.undoMenuTitle(forUndoActionName: name) ?? "Undo \(name)"
            return true
        }
        menuItem.title = undo?.undoMenuItemTitle ?? "Undo"
        return undo?.canUndo ?? false
    }

    override func cancelOperation(_ sender: Any?) {
        // Esc in a text field cancels that edit and keeps the window.
        if let editor = BatchFieldKeys.editor(in: self) {
            (editor.delegate as? NSTextField)?.abortEditing()
            makeFirstResponder(nil)
            return
        }
        escapeHandler?()
    }
}

/// Undo of an in-place batch (`BatchRunner.undo`), with a toast when some
/// files can't go back.
@MainActor
enum BatchUndo {
#if DEBUG
    /// The real reason when a replaced photo could not be put back
    /// (`BatchVictimNotRestoredError` says where each one is); the generic
    /// line for every other failure.
    nonisolated static func failureText(_ error: any Error) -> String {
        if let victims = error as? BatchVictimNotRestoredError { return victims.localizedDescription }
        return generalFailure(error)
    }
#endif

    /// The error's own reason, when it has one; a file that is gone is what
    /// the generic line is about.
    private nonisolated static func generalFailure(_ error: any Error) -> String {
        if case .notFound? = error as? FileOpsError { return BatchWindowController.Copy.undoFailed }
        guard let reason = ErrorReason.sentence(error) else { return BatchWindowController.Copy.undoFailed }
        return "Couldn't undo the whole batch. \(reason)"
    }

    /// The toast when Undo threw, names fitted to 20 characters.
    static func failureToast(_ error: any Error, fitsFourLines: (String) -> Bool) -> ToastContent {
        guard let victims = error as? BatchVictimNotRestoredError else {
            return ToastContent(generalFailure(error), kind: .error)
        }
        let pieces = BatchVictimNotRestoredError.pieces(inTrash: victims.inTrash, inBackups: victims.inBackups,
                                                        restoredAs: victims.restoredAs, name: BatchUndoToast.name)
        // The throw path carries no backup count (BatchRunner.undo throws instead of returning it).
        return BatchUndoToast.failure(main: pieces.main, restoredAs: pieces.restoredAs,
                                      alsoFailed: victims.alsoFailed.map(ErrorReason.line), notSaved: 0,
                                      fitsFourLines: fitsFourLines)
    }

    /// The last undo's work (tests wait on it).
    static var lastTask: Task<Void, Never>?

    static func run(runner: BatchRunner, result: BatchResult, toast: (@MainActor @Sendable (ToastContent) -> Void)?,
                    onUndone: (@MainActor () -> Void)? = nil) {
        let previous = lastTask
        // ⌘Q waits for the undo, and the system does not end the app during it.
        let hold = ActiveWorkHold(kind: .batchRun)
        hold.set(true, detail: "Undo Batch")
        lastTask = Task { @MainActor in
            defer { hold.set(false) }
            await previous?.value
            do {
                let report = try await runner.undo(result)
                onUndone?()
                SwappedPhotos.announce(result)
                // The undo's own count, never added to the batch's; photos restored under a new name are named too.
                if let content = BatchUndoToast.success(
                    restoredAs: report.restoredAs, notSaved: report.backupsNotSaved,
                    fitsTwoLines: { ToastTextFit.fits($0, lines: 2, kind: .text) },
                    fitsFourLines: { ToastTextFit.fits($0, lines: 4, kind: .error) }) { toast?(content) }
            } catch {
                toast?(failureToast(error, fitsFourLines: { ToastTextFit.fits($0, lines: 4, kind: .error) }))
            }
        }
    }
}

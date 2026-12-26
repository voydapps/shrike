//
//  KeptPhotosPresenter.swift
//  ShrikeUI
//
//  Shows the photos that exist only in the backups: one with a sentence,
//  several in a list with check boxes, at launch, from Settings and from the
//  message of a copy that failed. The texts are in `KeptPhotosNotice`.
//

import AppKit
import ShrikeCore
import ShrikeIO

@MainActor
enum KeptPhotosPresenter {

    /// What the buttons do. The look check uses one that does nothing.
    struct Work: Sendable {
        /// Puts photos back, each one whole or not at all.
        var putBack: @Sendable ([KeptPhoto]) async -> [(photo: KeptPhoto, result: KeptPhotosNotice.Result)]
        /// From now on normal backups.
        var release: @Sendable ([KeptPhoto]) async -> Void
        /// The user keeps the new photo instead. False: there is no new one, and nothing was released.
        var keepNew: @Sendable (KeptPhoto) async -> Bool = { _ in true }
        /// What is kept at this moment; nil: not known (the look check).
        var read: @Sendable () async -> [KeptPhoto]? = { nil }

        static func real(_ store: BackupStore, ratings: MetadataStore?) -> Work {
            Work(putBack: { photos in
                var results: [(photo: KeptPhoto, result: KeptPhotosNotice.Result)] = []
                var failed: [UUID: String?] = [:]
                for photo in photos {
                    do {
                        // One call for each photo: all its files get the same name.
                        let places = try await store.restoreHeld(photo.files, ratings: ratings)
                        results.append((photo, .back(photo.files.compactMap { places[$0] })))
                    } catch {
                        failed[photo.id] = ErrorReason.sentence(error)
                        results.append((photo, .gone))
                    }
                }
                guard !failed.isEmpty else { return results }
                // "Still safe" is said only of what is really still there.
                let kept = Set(await store.heldPhotos().map(\.photo))
                return results.map { photo, result in
                    guard let reason = failed[photo.id], kept.contains(photo.id) else { return (photo, result) }
                    return (photo, .stillKept(reason: reason))
                }
            }, release: { photos in
                await store.releaseHeld(photos.flatMap(\.files))
            }, keepNew: { await store.releaseHeldIfReplaced($0.files) }, read: { KeptPhoto.group(await store.heldPhotos()) })
        }
    }

    // MARK: At launch

    static let toldKey = "shrike.keptPhotos.told"

    static func presentAtLaunch(_ photos: [KeptPhoto], work: Work, defaults: UserDefaults = ShrikeDefaults.store) {
        let before = Set(defaults.stringArray(forKey: toldKey) ?? [])
        let (notice, told) = KeptPhotosNotice.make(photos, told: before)
        guard notice != nil else {
            if told != before { defaults.set(told.coldSorted(), forKey: toldKey) }
            return
        }
        RenameRecoveryPresenter.enqueue { _, done in
            Task { @MainActor in
                // It may have waited for a window for hours.
                let photos = await work.read() ?? photos
                let (notice, told) = KeptPhotosNotice.make(photos, told: before)
                guard let notice else { return done() }
                guard let window = RenameRecoveryPresenter.hostWindow() else {   // closed or busy meanwhile
                    presentAtLaunch(photos, work: work, defaults: defaults)
                    return done()
                }
                defaults.set(told.coldSorted(), forKey: toldKey)   // now it is really told
                switch notice {
                case .one(let photo): showQuestion(photo, on: window, work: work, done: done)
                case .list(let photos): showList(photos, on: window, work: work, done: done)
                }
            }
        }
    }

    // MARK: One photo

    static func makeQuestionAlert(_ question: KeptPhotosNotice.Question) -> NSAlert {
        let hasOther = question.buttons.count > 1
        let alert = ShrikeAlert.make(message: question.title, information: nil, style: .informational, buttons: question.buttons.map { button in
            switch (button.answer, button.isDefault) {
            case (.notNow, true): return hasOther ? .safeCancel(button.title) : ShrikeAlert.Button(button.title, role: .default)
            case (.notNow, false): return .cancel(button.title)
            default: return ShrikeAlert.Button(button.title, role: button.isDefault ? .default : .normal)
            }
        })
        alert.accessoryView = RenameRecoveryPresenter.bodyLabel(question.text)
        alert.window.preventsApplicationTerminationWhenModal = false
        return alert
    }

    /// Every code that is not a button's (⌘Q ends the sheet with one) is Not Now.
    static func answer(_ response: NSApplication.ModalResponse, _ question: KeptPhotosNotice.Question) -> KeptPhotosNotice.Answer {
        ShrikeAlert.index(of: response, buttonCount: question.buttons.count).map { question.buttons[$0].answer } ?? .notNow
    }

    private static func showQuestion(_ photo: KeptPhoto, on window: NSWindow, work: Work, done: @escaping @MainActor () -> Void) {
        let question = KeptPhotosNotice.question(photo, days: Prefs.backupRetentionDays)
        present(makeQuestionAlert(question), on: window) { response in
            act(answer(response, question), [photo], on: window, work: work, done: done)
        }
    }

    // MARK: Several

    /// The list from Settings or from a message: reads what is kept now.
    static func openList(on window: NSWindow?, store: BackupStore, ratings: MetadataStore?, done: @escaping @MainActor () -> Void = {}) {
        Task { @MainActor in
            // Waits for a running copy: not in silence.
            let photos = await SlowWork.watch("Looking for kept photos", on: window.flatMap { RenameRecoveryPresenter.toastHost(in: $0) }, after: .seconds(1)) {
                KeptPhoto.group(await store.heldPhotos())
            }
            guard let window, window.attachedSheet == nil else { return done() }
            guard !photos.isEmpty else {
                RenameRecoveryPresenter.toastHost(in: window)?.show(ToastContent("No photo exists only in Shrike's backups any more."))
                return done()
            }
            showList(photos, on: window, work: .real(store, ratings: ratings), done: done)
        }
    }

    static func makeListAlert(_ photos: [KeptPhoto]) -> (alert: NSAlert, list: KeptPhotosList) {
        let alert = ShrikeAlert.make(message: KeptPhotosNotice.listTitle(photos.count), information: KeptPhotosNotice.listText(photos),
                                     style: .informational,
                                     buttons: [.cancel("Not Now"), ShrikeAlert.Button("Don't Put Back…"), ShrikeAlert.Button("Put Back", role: .default)])
        let list = KeptPhotosList(photos)
        alert.accessoryView = list
        alert.window.preventsApplicationTerminationWhenModal = false
        alert.window.initialFirstResponder = list.rows.first
        // NSAlert keeps its buttons right to left: Put Back, Don't Put Back…, Not Now.
        let actions = Array(alert.buttons.prefix(2))
        list.onChange = { ticked in actions.forEach { $0.isEnabled = !ticked.isEmpty } }
        list.onChange?(list.ticked)
        return (alert, list)
    }

    private static func showList(_ photos: [KeptPhoto], on window: NSWindow, work: Work, done: @escaping @MainActor () -> Void) {
        let (alert, list) = makeListAlert(photos)
        present(alert, on: window) { response in
            let answers: [KeptPhotosNotice.Answer] = [.notNow, .dontPutBack, .putBack]
            let answer = ShrikeAlert.index(of: response, buttonCount: 3).map { answers[$0] } ?? .notNow
            act(list.ticked.isEmpty ? .notNow : answer, list.ticked, on: window, work: work, done: done)
        }
    }

    // MARK: The answers

    /// Where photos went that this run of the app put back: a second question
    /// about one of them can still be open.
    private static var putBackAt: [UUID: [URL]] = [:]

    private static func putBack(_ photos: [KeptPhoto], _ work: Work) async -> [(photo: KeptPhoto, result: KeptPhotosNotice.Result)] {
        var results = await work.putBack(photos)
        for (index, one) in results.enumerated() {
            switch one.result {
            case .back(let urls): putBackAt[one.photo.id] = urls
            case .gone:
                let place = one.photo.folder.appendingPathComponent(one.photo.name)
                if let urls = putBackAt[one.photo.id], let first = urls.first, await RealFile.exists(first) { results[index].result = .back(urls) }
                // It came back by itself while the question was open. A name that another photo had is no proof.
                else if one.photo.state != .nameTaken, await RealFile.exists(place) { results[index].result = .there(place) }
            case .stillKept, .there: break
            }
        }
        return results
    }

    static func act(_ answer: KeptPhotosNotice.Answer, _ photos: [KeptPhoto], on window: NSWindow, work: Work, done: @escaping @MainActor () -> Void) {
        let host = RenameRecoveryPresenter.toastHost(in: window)
        switch answer {
        case .notNow:
            done()
        case .putBack, .keepBoth:
            Task { @MainActor in
                let results = await SlowWork.watch("Putting photos back", on: host, after: .seconds(1)) { await putBack(photos, work) }
                SwappedPhotos.announce(results.flatMap { one -> [URL] in if case .back(let urls) = one.result { return urls } else { return [] } })
                if let told = KeptPhotosNotice.told(results) {
                    var content = ToastContent(told.text, kind: told.isError ? .error : .text, actionTitle: told.show.isEmpty ? nil : "Show in Finder")
                    content.customDuration = RenameRecoveryPresenter.toastDuration
                    host?.show(content) { NSWorkspace.shared.activateFileViewerSelecting(told.show) }
                }
                done()
            }
        case .keepNewOne:
            // Its text already said what happens to the old copy. But the text
            // may be old: without the new photo the copy is the only one.
            Task { @MainActor in
                guard let photo = photos.first, !(await work.keepNew(photo)),
                      let now = await work.read()?.first(where: { $0.id == photo.id }) else { return done() }
                showQuestion(now, on: window, work: work, done: done)
            }
        case .dontPutBack:
            let copy = KeptPhotosNotice.release(photos, days: Prefs.backupRetentionDays)
            let alert = ShrikeAlert.make(message: copy.title, information: copy.text,
                                         buttons: [.safeCancel(), ShrikeAlert.Button("Delete Later", role: .destructive)])
            alert.window.preventsApplicationTerminationWhenModal = false
            present(alert, on: window) { response in
                guard ShrikeAlert.index(of: response, buttonCount: 2) == 1 else { return done() }
                Task { @MainActor in await work.release(photos); done() }
            }
        }
    }

    /// Test seam: answers instead of showing.
    static var presentForTesting: ((NSAlert) -> NSApplication.ModalResponse)?

    private static func present(_ alert: NSAlert, on window: NSWindow, _ completion: @escaping @MainActor (NSApplication.ModalResponse) -> Void) {
        if let presentForTesting { return completion(presentForTesting(alert)) }
        RenameRecoveryPresenter.shownSheet = alert.window
        ShrikeAlert.present(alert, on: window) { response in
            RenameRecoveryPresenter.shownSheet = nil
            completion(response)
        }
    }

    // MARK: Look check

    #if DEBUG
    /// `-ShrikeDebugKeptPreview missing|taken|disk|many`: fake photos 3 s after
    /// launch. `bandSafe|bandBoth|bandSeveral`: the Browser's band after a copy.
    /// The buttons change nothing on the disk.
    static func debugPreviewIfAsked() -> Bool {
        guard let i = CommandLine.arguments.firstIndex(of: "-ShrikeDebugKeptPreview"), i + 1 < CommandLine.arguments.count else { return false }
        let which = CommandLine.arguments[i + 1]
        if which.hasPrefix("band") {
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(3))
                let (text, kind, buttons): (String, InlineNotice.Kind, [String]) = switch which {
                case "bandBoth": ("“IMG_0042.jpg” is in both folders. It was changed during the move, so Shrike did not delete it from “Camera”.", .info, ["Show in Finder"])
                case "bandSeveral": ("The old photos of 2 of them are safe in Shrike's backups. Copied 38 of 40 photos to “Trips”. 2 weren't copied. The disk is full.", .error,
                                     ["Show List…", "Kept Photos…", "Undo"])
                default: ("The old “IMG_0042.jpg” is safe in Shrike's backups. The new one was not copied: the disk is full.", .error, ["Kept Photos…"])
                }
                WindowCoordinator.shared.browsers.first?.showTransferFailure(text, kind: kind, buttons: buttons.map { ($0, {}) })
            }
            return true
        }
        let folder = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Pictures/Trips")
        func fake(_ n: Int, _ state: HeldPhoto.State) -> KeptPhoto {
            KeptPhoto(id: UUID(), files: [UUID()], name: n == 3 ? "A very long name of a photo from the summer holidays by the sea 2026.jpg" : "IMG_00\(42 + n).jpg",
                      hasRAW: n.isMultiple(of: 4), isPhoto: true, folder: state == .folderUnavailable ? URL(fileURLWithPath: "/Volumes/CARD/DCIM") : folder,
                      state: state, missingDisk: state == .folderUnavailable ? "CARD" : nil, since: Date())
        }
        let states: [HeldPhoto.State] = [.missing, .nameTaken, .folderUnavailable]
        let photos: [KeptPhoto] = switch which {
        case "taken": [fake(0, .nameTaken)]
        case "disk": [fake(0, .folderUnavailable)]
        case "many": (0..<12).map { fake($0, states[$0 % 3]) }
        default: [fake(0, .missing)]
        }
        let nothing = Work(putBack: { photos in photos.map { ($0, .back([$0.folder.appendingPathComponent($0.name)])) } }, release: { _ in })
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(3))
            RenameRecoveryPresenter.enqueue { window, done in
                if photos.count == 1 { showQuestion(photos[0], on: window, work: nothing, done: done) } else { showList(photos, on: window, work: nothing, done: done) }
            }
        }
        return true
    }
    #endif
}

// MARK: - The list

/// One check box for each photo: its name, and under it the folder and what is
/// in the way. At most five rows high, then it scrolls. ↑ ↓ move, Space ticks.
@MainActor
final class KeptPhotosList: NSScrollView {
    static let width: CGFloat = 400
    static let rowHeight: CGFloat = 44
    static let mostRows = 5

    private let photos: [KeptPhoto]
    private(set) var rows: [Row] = []
    var onChange: (([KeptPhoto]) -> Void)?
    var ticked: [KeptPhoto] { zip(photos, rows).filter { $0.1.state == .on }.map(\.0) }

    init(_ photos: [KeptPhoto]) {
        self.photos = photos
        let height = CGFloat(min(photos.count, Self.mostRows)) * Self.rowHeight
        super.init(frame: NSRect(x: 0, y: 0, width: Self.width, height: height))
        hasVerticalScroller = photos.count > Self.mostRows
        borderType = .lineBorder
        drawsBackground = false
        let page = Page(frame: NSRect(x: 0, y: 0, width: Self.width - 2, height: CGFloat(photos.count) * Self.rowHeight))
        for (index, photo) in photos.enumerated() {
            let row = Row(photo)
            row.target = self
            row.action = #selector(changed)
            row.list = self
            row.frame = NSRect(x: 10, y: CGFloat(index) * Self.rowHeight + 5, width: page.frame.width - 26, height: 18)
            // What happens comes first: a long folder is cut, not this.
            let state = KeptPhotosNotice.stateText(photo) + " · "
            let place = NSTextField(labelWithString: state + photo.folderText)
            place.font = .systemFont(ofSize: 11)
            place.textColor = .secondaryLabelColor
            place.lineBreakMode = .byTruncatingTail
            place.toolTip = state + UserFacingPath.string(photo.folder)
            place.setAccessibilityElement(false)   // the box says it
            place.frame = NSRect(x: 30, y: CGFloat(index) * Self.rowHeight + 23, width: page.frame.width - 46, height: 15)
            rows.append(row)
            page.addSubview(row)
            page.addSubview(place)
        }
        documentView = page
        setAccessibilityLabel("Kept photos")
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    @objc private func changed() { onChange?(ticked) }

    fileprivate func move(from row: Row, by step: Int) {
        guard let index = rows.firstIndex(of: row), rows.indices.contains(index + step) else { return }
        window?.makeFirstResponder(rows[index + step])
        rows[index + step].scrollToVisible(rows[index + step].bounds.insetBy(dx: 0, dy: -20))
    }

    private final class Page: NSView { override var isFlipped: Bool { true } }

    final class Row: NSButton {
        fileprivate weak var list: KeptPhotosList?

        init(_ photo: KeptPhoto) {
            super.init(frame: .zero)
            setButtonType(.switch)
            let font = NSFont.systemFont(ofSize: 13), rest = String(photo.fullName.dropFirst(photo.name.count))
            self.font = font
            // A checkbox cuts its title at the end, whatever its line break mode says.
            title = FileNameFit.fit(photo.name) { ($0 + rest as NSString).size(withAttributes: [.font: font]).width < KeptPhotosList.width - 55 } + rest
            state = KeptPhotosNotice.isTickedAtFirst(photo) ? .on : .off
            toolTip = photo.fullName
            setAccessibilityLabel([photo.fullName, photo.folderText, KeptPhotosNotice.stateText(photo)].joined(separator: ", "))
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError() }

        override func keyDown(with event: NSEvent) {
            switch event.keyCode {
            case 126: list?.move(from: self, by: -1)
            case 125: list?.move(from: self, by: 1)
            default: super.keyDown(with: event)
            }
        }
    }
}

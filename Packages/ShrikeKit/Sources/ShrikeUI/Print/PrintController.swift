//
//  PrintController.swift
//  ShrikeUI
//
//  File ▸ Print… and Page Setup…. The viewer prints the
//  shown photo, the Browser the selection, one photo per page, through
//  `NSPrintOperation` with the shared `NSPrintInfo`, the print panel with
//  its preview, and a hosted SwiftUI accessory (Scaling, file name).
//
//  * All photos are made ready before the panel opens: the full-resolution,
//    oriented, uncached output decode (`OutputDecoder`), in the file's
//    colour space, stored as a compact copy (`PrintSpool`). Never on the
//    main thread, and the main thread never waits for it. After 300 ms a
//    "Getting photos ready" sheet shows progress and Cancel.
//  * A photo that can't be read is named before the panel opens, and left
//    out if the user prints the others. A full disk stops the job. So a page
//    never comes out empty.
//  * Drawing a page reads that photo's copy and lets it go again. The copies
//    have pixels for more than the usual paper (`PrintSizing`), so another
//    paper size or scaling in the panel needs no new work.
//  * The page orientation follows the (first) photo; the user can still
//    change it in the panel.
//

import AppKit
import SwiftUI
import ImageIO
import os
import ShrikeCore

// MARK: - Page geometry (pure)

/// One photo to print: its file and what its header says.
struct PrintPage: Sendable, Equatable {
    let url: URL
    let name: String
    /// Pixel size after EXIF orientation; nil when unreadable.
    let pixelSize: CGSize?
    /// `kCGImagePropertyDPIWidth`; nil when missing.
    let dpi: Double?

    /// Reads the header (file I/O: never on the main thread).
    static func read(_ url: URL) -> PrintPage {
        let info = try? PhotoInfo.readSync(url)
        return PrintPage(url: url, name: url.lastPathComponent, pixelSize: info?.pixelSize, dpi: info?.dpi)
    }
}

enum PrintLayout {

    /// Ink-free edge kept on every side, even on a borderless printer.
    static let minimumMargin: CGFloat = 18
    /// "Print file name under the image": one 9 pt line under it.
    static let nameFontSize: CGFloat = 9
    static let nameLineHeight: CGFloat = 18
    /// Actual size without a DPI in the file.
    static let fallbackPPI: Double = 300

    /// Landscape photo → landscape page; square and portrait → portrait.
    static func orientation(for pixelSize: CGSize?) -> NSPrintInfo.PaperOrientation {
        guard let size = pixelSize else { return .portrait }
        return size.width > size.height ? .landscape : .portrait
    }

    /// The part of a page's content for the photo (the name line is cut
    /// off the bottom when it is on). `content` is in a flipped view.
    static func imageArea(content: CGRect, showFileName: Bool) -> CGRect {
        guard showFileName else { return content }
        var area = content
        area.size.height = max(0, area.height - nameLineHeight)
        return area
    }

    /// Where the photo is drawn: Fit = largest inside `area`; Fill =
    /// covers it (the caller clips, a centred crop); Actual size = the
    /// file's DPI (300 ppi when missing), centred (clipped when larger).
    static func imageRect(pixelSize: CGSize, dpi: Double?, scaling: PrintSettings.Scaling,
                          in area: CGRect) -> CGRect {
        guard pixelSize.width > 0, pixelSize.height > 0, area.width > 0, area.height > 0 else { return .zero }
        let scale: CGFloat
        switch scaling {
        case .fit: scale = min(area.width / pixelSize.width, area.height / pixelSize.height)
        case .fill: scale = max(area.width / pixelSize.width, area.height / pixelSize.height)
        case .actual:
            let ppi = (dpi ?? 0) > 0 ? dpi! : fallbackPPI
            scale = CGFloat(72 / ppi)
        }
        let size = CGSize(width: pixelSize.width * scale, height: pixelSize.height * scale)
        return CGRect(x: area.midX - size.width / 2, y: area.midY - size.height / 2,
                      width: size.width, height: size.height)
    }
}

/// How many pixels a photo keeps for printing. Decided once, before the
/// panel: it must also do for the paper and the scaling chosen there.
enum PrintSizing {
    /// Photo printers work at 300 to 360 pixels per inch of paper; more
    /// cannot be seen.
    static let ppi: CGFloat = 360
    /// A2, in points. Enough pixels to fill it are kept (about 53 megapixels
    /// for a 3:2 photo), so photos from most cameras keep every pixel.
    static let largestUsualPaper = CGSize(width: 1191, height: 1684)

    /// The long edge to keep; `Int.max` = every pixel. A larger paper chosen
    /// before counts, and Actual size keeps everything: its pixels decide how
    /// large the photo prints.
    static func longEdge(pixelSize: CGSize, scaling: PrintSettings.Scaling, paper: CGSize) -> Int {
        guard scaling != .actual, pixelSize.width > 0, pixelSize.height > 0 else { return .max }
        func edges(_ size: CGSize) -> (short: CGFloat, long: CGFloat) { (min(size.width, size.height), max(size.width, size.height)) }
        let photo = edges(pixelSize), usual = edges(largestUsualPaper), chosen = edges(paper)
        // The photo covers the paper turned its way (Fill; Fit needs less).
        let scale = max(max(usual.short, chosen.short) / photo.short, max(usual.long, chosen.long) / photo.long)
        let needed = (photo.long * scale / 72 * ppi).rounded()
        return needed < photo.long ? Int(needed) : .max
    }
}

// MARK: - The photos of a job

/// What became of each photo. Filled off the main thread, read by the wait
/// before the panel.
final class PrintPreparation: Sendable {
    enum Photo: Sendable, Equatable { case ready(PrintSpool.Copy), unreadable }
    private struct State {
        var photos: [Int: Photo] = [:]
        var failure: PrintSpool.Failure?
    }
    private let state = OSAllocatedUnfairLock(initialState: State())

    func set(_ photo: Photo, at index: Int) { state.withLock { $0.photos[index] = photo } }
    /// A copy could not be written: the job stops.
    func fail(_ failure: PrintSpool.Failure) { state.withLock { if $0.failure == nil { $0.failure = failure } } }

    var doneCount: Int { state.withLock { $0.photos.count } }
    var failure: PrintSpool.Failure? { state.withLock { $0.failure } }
    /// nil = unreadable, or not done.
    func copy(at index: Int) -> PrintSpool.Copy? {
        state.withLock { if case .ready(let copy)? = $0.photos[index] { return copy } else { return nil } }
    }
}

// MARK: - The print view

/// One photo per page, drawn per `PrintSettings`.
@MainActor
final class PrintPagesView: NSView {

    private(set) var pages: [PrintPage]
    var scaling: PrintSettings.Scaling = .fit
    var showFileName = false
    /// The print info used outside a print operation (tests).
    var fallbackPrintInfo: NSPrintInfo
    /// A page's copy, read for drawing (0-based). nil = it can't be read.
    var photo: (Int) -> CGImage? = { _ in nil }

    init(pages: [PrintPage], printInfo: NSPrintInfo) {
        self.pages = pages
        self.fallbackPrintInfo = printInfo
        super.init(frame: .zero)
        sizeToPages()
    }

    /// Before the job runs: some photos are left out.
    func setPages(_ pages: [PrintPage]) {
        self.pages = pages
        sizeToPages()
    }

    private func sizeToPages() {
        setFrameSize(NSSize(width: pageSize.width, height: pageSize.height * CGFloat(max(1, pages.count))))
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }

    private var printInfo: NSPrintInfo { NSPrintOperation.current?.printInfo ?? fallbackPrintInfo }

    /// The page's content size: the paper less the margins.
    var pageSize: CGSize {
        let info = printInfo
        let paper = info.paperSize
        return CGSize(width: max(1, paper.width - info.leftMargin - info.rightMargin),
                      height: max(1, paper.height - info.topMargin - info.bottomMargin))
    }

    override func knowsPageRange(_ range: NSRangePointer) -> Bool {
        let size = pageSize
        setFrameSize(NSSize(width: size.width, height: size.height * CGFloat(max(1, pages.count))))
        range.pointee = NSRange(location: 1, length: pages.count)
        return true
    }

    override func rectForPage(_ page: Int) -> NSRect {
        let size = pageSize
        return NSRect(x: 0, y: CGFloat(page - 1) * size.height, width: size.width, height: size.height)
    }

    /// Where page `index` (0-based) draws its photo, in view coordinates.
    func imageRect(forPage index: Int) -> CGRect? {
        guard pages.indices.contains(index), let size = pages[index].pixelSize else { return nil }
        let area = PrintLayout.imageArea(content: rectForPage(index + 1), showFileName: showFileName)
        return PrintLayout.imageRect(pixelSize: size, dpi: pages[index].dpi, scaling: scaling, in: area)
    }

    override func draw(_ dirtyRect: NSRect) {
        for index in pages.indices {
            let page = rectForPage(index + 1)
            guard page.intersects(dirtyRect) else { continue }
            // The whole job draws in one turn of the run loop: without a pool
            // per page every photo lives until the last page is printed.
            autoreleasepool { drawPage(index, in: page) }
        }
    }

    private func drawPage(_ index: Int, in page: CGRect) {
        let area = PrintLayout.imageArea(content: page, showFileName: showFileName)
        if let image = photo(index), let rect = imageRect(forPage: index) {
            NSGraphicsContext.saveGraphicsState()
            NSBezierPath(rect: area).addClip()
            // Straight to CoreGraphics: an `NSImage` keeps a second copy of
            // the pixels until the whole job is printed.
            if let context = NSGraphicsContext.current?.cgContext {
                context.interpolationQuality = .high
                context.translateBy(x: rect.minX, y: rect.maxY)   // the view is flipped
                context.scaleBy(x: 1, y: -1)
                context.draw(image, in: CGRect(origin: .zero, size: rect.size))
            }
            NSGraphicsContext.restoreGraphicsState()
        } else {
            // Only when the temporary disk itself fails while printing; the
            // user is told afterwards.
            drawName(pages[index].name, centredIn: area, color: .black, size: 11)
        }
        if showFileName {
            let line = CGRect(x: page.minX, y: area.maxY, width: page.width, height: PrintLayout.nameLineHeight)
            drawName(pages[index].name, centredIn: line, color: .black, size: PrintLayout.nameFontSize)
        }
    }

    private func drawName(_ name: String, centredIn rect: CGRect, color: NSColor, size: CGFloat) {
        let style = NSMutableParagraphStyle()
        style.alignment = .center
        style.lineBreakMode = .byTruncatingMiddle
        let attributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: size), .foregroundColor: color, .paragraphStyle: style,
        ]
        let text = name as NSString
        let height = text.size(withAttributes: attributes).height
        text.draw(in: CGRect(x: rect.minX + 4, y: rect.midY - height / 2, width: max(0, rect.width - 8), height: height),
                  withAttributes: attributes)
    }
}

// MARK: - Accessory (hosted SwiftUI)

@MainActor
final class PrintAccessoryModel: ObservableObject {
    @Published var scaling: PrintSettings.Scaling { didSet { onChange?() } }
    @Published var showFileName: Bool { didSet { onChange?() } }
    var onChange: (() -> Void)?

    init(settings: PrintSettings) {
        scaling = settings.scaling
        showFileName = settings.showFileName
    }
}

struct PrintAccessoryView: View {
    @ObservedObject var model: PrintAccessoryModel

    var body: some View {
        Form {
            Picker("Scaling:", selection: $model.scaling) {
                Text("Fit to page").tag(PrintSettings.Scaling.fit)
                Text("Fill page (crops)").tag(PrintSettings.Scaling.fill)
                Text("Actual size").tag(PrintSettings.Scaling.actual)
            }
            .pickerStyle(.radioGroup)
            .horizontalRadioGroupLayout()
            Toggle("Print file name under the photo", isOn: $model.showFileName)
        }
        .padding(16)
        .fixedSize()
    }
}

/// The panel's Shrike section. Its KVO keys redraw the preview.
@MainActor
final class PrintAccessoryController: NSViewController, NSPrintPanelAccessorizing {

    let model: PrintAccessoryModel
    @objc dynamic var scalingValue: String
    @objc dynamic var showsFileName: Bool

    init(model: PrintAccessoryModel) {
        self.model = model
        scalingValue = model.scaling.rawValue
        showsFileName = model.showFileName
        super.init(nibName: nil, bundle: nil)
        title = "Shrike"
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func loadView() {
        let host = NSHostingView(rootView: PrintAccessoryView(model: model))
        host.frame = NSRect(origin: .zero, size: host.fittingSize)
        view = host
    }

    func settingsChanged() {
        scalingValue = model.scaling.rawValue
        showsFileName = model.showFileName
    }

    func localizedSummaryItems() -> [[NSPrintPanel.AccessorySummaryKey: String]] {
        let scaling: String
        switch model.scaling {
        case .fit: scaling = "Fit to page"
        case .fill: scaling = "Fill page (crops)"
        case .actual: scaling = "Actual size"
        }
        return [
            [.itemName: "Scaling", .itemDescription: scaling],
            [.itemName: "File name", .itemDescription: model.showFileName ? "On" : "Off"],
        ]
    }

    func keyPathsForValuesAffectingPreview() -> Set<String> {
        ["scalingValue", "showsFileName"]
    }
}

// MARK: - The job

@MainActor
final class PrintController: NSObject {

    /// Tests build the job and never run the panel.
    nonisolated(unsafe) static var presentsPanels = true
    private(set) static var lastForTesting: PrintController?
    /// Jobs whose panel is up (the operation doesn't keep us alive).
    private static var running: [PrintController] = []

    private(set) var pages: [PrintPage]
    let printInfo: NSPrintInfo
    let view: PrintPagesView
    let accessory: PrintAccessoryController
    private let settingsStore: PrintSettingsStore
    let preparation = PrintPreparation()
    private(set) var spool: PrintSpool?
    private var work: Task<Void, Never>?
    /// The copy of each page, once the panel may open.
    private var copies: [PrintSpool.Copy] = []
    /// Pages whose copy could not be read back while printing.
    private var notDrawn: Set<Int> = []
    /// The window the panel runs on (messages go there).
    weak var hostWindow: NSWindow?

    /// Writes the turns just pressed, reads the headers off the main
    /// thread, then shows the panel.
    static func start(urls: [URL], window: NSWindow?, settingsStore: PrintSettingsStore = .standard) {
        guard !urls.isEmpty else { return }
        let hadWindow = window != nil
        // Queued in this step, so the turns just pressed are in the line first.
        let places = Task { @MainActor in await OrientationWrites.finishTurnsAndFind(urls) }
        Task { @MainActor [weak window] in
            // Before the progress sheet can show: a slow disk is not silent here either.
            let pages = await SlowWork.watch(PrintWait.title, on: window.flatMap { RenameRecoveryPresenter.toastHost(in: $0) }) {
                let urls = await places.value   // a photo on its way to another folder prints from there
                return await Task.detached(priority: .userInitiated) { urls.map(PrintPage.read) }.value
            }
            let controller = PrintController(pages: pages, printInfo: NSPrintInfo.shared, settingsStore: settingsStore)
            lastForTesting = controller
            controller.startPreparing()
            guard presentsPanels else { return }
            guard await controller.prepare(on: window) else { controller.finish(); return }
            // The window was closed while the photos got ready: nothing runs.
            guard canRun(hadWindow: hadWindow, window: window),
                  await controller.settle(ask: { message, information, buttons in
                      await ShrikeAlert.run(message: message, information: information, buttons: buttons, on: window)
                  }),
                  canRun(hadWindow: hadWindow, window: window) else { controller.finish(); return }
            controller.hostWindow = window
            controller.run(on: window)
        }
    }

    /// Started without a window (free-standing panel), or its window is
    /// still open (minimised or the app hidden counts as open).
    static func canRun(hadWindow: Bool, window: NSWindow?) -> Bool {
        guard hadWindow else { return true }
        guard let window else { return false }
        return window.isVisible || window.isMiniaturized || NSApp?.isHidden == true
    }

    // MARK: Getting photos ready

    /// Waits on the main actor without blocking it until every photo is
    /// ready or found unreadable, a copy can't be written, or
    /// `PrintWait.timeout` passes. After 300 ms a sheet shows the progress
    /// with Cancel. False: the user cancelled (no print job).
    func prepare(on window: NSWindow?) async -> Bool {
        let start = ContinuousClock.now
        var clock = PrintWait.Clock(start: start)
        var sheet: PrintPrepSheet?
        defer { sheet?.close() }
        while preparation.failure == nil {
            let now = ContinuousClock.now
            let done = preparation.doneCount
            switch PrintWait.decide(elapsed: now - start, sinceProgress: clock.sinceProgress(done: done, now: now),
                                    done: done, total: pages.count,
                                    sheetShown: sheet != nil, cancelled: sheet?.cancelled ?? false) {
            case .ready: return true
            case .timedOut:
                // Not unreadable: a disk or a share that went away, perhaps.
                preparation.fail(.timedOut)
            case .cancel:
                work?.cancel()
                return false
            case .showSheet:
                // On the window; app-modal when none. Both print entry
                // points always have a window (viewer, browser), so with none
                // Shrike just waits without a sheet.
                if let window { sheet = PrintPrepSheet(on: window, total: pages.count) }
            case .wait: break
            }
            sheet?.update(done: done)
            try? await Task.sleep(for: .milliseconds(30))
        }
        work?.cancel()
        return true
    }

    /// After `prepare`: tells what went wrong, before anything prints.
    /// Photos that can't be read are named and left out if the user agrees.
    /// False: nothing is printed.
    func settle(ask: (String, String, [ShrikeAlert.Button]) async -> Int?) async -> Bool {
        if let failure = preparation.failure {
            let text = PrintWait.stopped(failure, photos: pages.count)
            _ = await ask(text.message, text.information, [ShrikeAlert.Button("OK", role: .default)])
            return false
        }
        let found = pages.indices.map { preparation.copy(at: $0) }
        let missing = zip(pages, found).filter { $0.1 == nil }.map(\.0.name)
        if !missing.isEmpty {
            let text = PrintWait.unreadable(missing, total: pages.count)
            guard missing.count < pages.count else {
                _ = await ask(text.message, text.information, [ShrikeAlert.Button("OK", role: .default)])
                return false
            }
            let others = pages.count - missing.count
            guard await ask(text.message, text.information,
                            [.cancel(), ShrikeAlert.Button(others == 1 ? "Print the Other Photo" : "Print the Other \(others) Photos",
                                                           role: .default)]) == 1
            else { return false }
        }
        copies = found.compactMap { $0 }
        pages = zip(pages, found).compactMap { page, copy in
            // Always the size of the decoded picture: the header was read
            // earlier, and a photo turned since then would come out stretched.
            copy.map { PrintPage(url: page.url, name: page.name, pixelSize: $0.sourceSize, dpi: page.dpi) }
        }
        view.setPages(pages)
        Self.configure(printInfo, for: pages)
        return true
    }

    /// One line after printing when the temporary disk failed meanwhile.
    private func tellNotDrawn(on window: NSWindow?) {
        guard let text = PrintWait.notPrintedLine(notDrawn.count), let window,
              let host = RenameRecoveryPresenter.toastHost(in: window) else { return }
        host.show(ToastContent(text, kind: .error))
    }

    /// File ▸ Page Setup… on the shared print info.
    static func runPageSetup(on window: NSWindow?) {
        let layout = NSPageLayout()
        if let window {
            layout.beginSheet(using: NSPrintInfo.shared, on: window, completionHandler: nil)
        } else {
            layout.runModal(with: NSPrintInfo.shared)
        }
    }

    init(pages: [PrintPage], printInfo: NSPrintInfo, settingsStore: PrintSettingsStore = .standard) {
        self.pages = pages
        self.printInfo = printInfo
        self.settingsStore = settingsStore
        let settings = settingsStore.load()
        Self.configure(printInfo, for: pages)
        view = PrintPagesView(pages: pages, printInfo: printInfo)
        view.scaling = settings.scaling
        view.showFileName = settings.showFileName
        accessory = PrintAccessoryController(model: PrintAccessoryModel(settings: settings))
        super.init()
        accessory.model.onChange = { [weak self] in self?.settingsChanged() }
        view.photo = { [weak self] in self?.photo(forPage: $0) }
    }

    /// Orientation from the first photo; margins at the printable area
    /// (at least 18 pt); the page centred.
    static func configure(_ info: NSPrintInfo, for pages: [PrintPage]) {
        info.orientation = PrintLayout.orientation(for: pages.first?.pixelSize)
        let paper = info.paperSize
        let printable = info.imageablePageBounds
        let minimum = PrintLayout.minimumMargin
        info.leftMargin = max(minimum, printable.minX)
        info.bottomMargin = max(minimum, printable.minY)
        info.rightMargin = max(minimum, paper.width - printable.maxX)
        info.topMargin = max(minimum, paper.height - printable.maxY)
        info.isHorizontallyCentered = true
        info.isVerticallyCentered = true
        info.horizontalPagination = .clip
        info.verticalPagination = .clip
    }

    private func settingsChanged() {
        let model = accessory.model
        view.scaling = model.scaling
        view.showFileName = model.showFileName
        view.needsDisplay = true
        settingsStore.update {
            $0.scaling = model.scaling
            $0.showFileName = model.showFileName
        }
        accessory.settingsChanged()
    }

    // MARK: The compact copies

    /// Photos worked on at once.
    nonisolated static let lanes = 3

    /// Decodes and stores every photo off the main thread. `makeSpool`: test
    /// seam for a full disk.
    func startPreparing(makeSpool: (Int) throws -> PrintSpool = { try PrintSpool(photos: $0) }) {
        let spool: PrintSpool
        do { spool = try makeSpool(pages.count) } catch {
            preparation.fail(error as? PrintSpool.Failure ?? .cannotWrite)
            return
        }
        self.spool = spool
        let pages = self.pages, preparation = self.preparation
        let scaling = view.scaling, paper = printInfo.paperSize
        work = Task.detached(priority: .userInitiated) {
            await withTaskGroup(of: Void.self) { group in
                for lane in 0..<min(Self.lanes, pages.count) {
                    group.addTask {
                        for index in stride(from: lane, to: pages.count, by: Self.lanes) {
                            guard !Task.isCancelled, preparation.failure == nil else { return }
                            await Self.prepare(pages[index].url, at: index, scaling: scaling, paper: paper,
                                               into: spool, preparation)
                        }
                    }
                }
            }
            MemoryRelief.schedule()   // the encoders' leftovers
        }
    }

    nonisolated private static func prepare(_ url: URL, at index: Int, scaling: PrintSettings.Scaling, paper: CGSize,
                                            into spool: PrintSpool, _ preparation: PrintPreparation) async {
        #if DEBUG
        let debugDelay = DebugReviewOptions.current.printLoadDelay
        if debugDelay > 0 { try? await Task.sleep(for: .seconds(debugDelay)) }
        #endif
        let decoded = try? await OutputDecoder.decode(url: url)
        // Cancelled is not unreadable.
        guard !Task.isCancelled else { return }
        guard let image = decoded else { return preparation.set(.unreadable, at: index) }
        let size = CGSize(width: image.width, height: image.height)
        do {
            // The pool: the encoders leave whole photos in it.
            let copy = try autoreleasepool { () throws -> PrintSpool.Copy? in
                let edge = PrintSizing.longEdge(pixelSize: size, scaling: scaling, paper: paper)
                guard let flat = PrintCopy.flattened(image, longEdge: edge), let data = PrintCopy.encode(flat) else { return nil }
                return try spool.append(data, sourceSize: size)
            }
            guard !Task.isCancelled else { return }
            preparation.set(copy.map(PrintPreparation.Photo.ready) ?? .unreadable, at: index)
        } catch PrintSpool.Failure.closed {
            // The job ended.
        } catch {
            preparation.fail(error as? PrintSpool.Failure ?? .cannotWrite)
        }
    }

    private func photo(forPage index: Int) -> CGImage? {
        guard copies.indices.contains(index), let image = spool?.image(copies[index]) else {
            notDrawn.insert(index)
            return nil
        }
        return image
    }

#if DEBUG
    /// Waits for the background work to end (tests).
    func waitForPreparation() async { await work?.value }
#endif

    func run(on window: NSWindow?) {
        let operation = NSPrintOperation(view: view, printInfo: printInfo)
        operation.jobTitle = pages.count == 1 ? pages[0].name : "\(pages.count) photos"
        operation.showsPrintPanel = true
        operation.showsProgressPanel = true
        operation.canSpawnSeparateThread = false
        let panel = operation.printPanel
        panel.options.insert([.showsPreview, .showsPaperSize, .showsOrientation, .showsCopies, .showsPageRange])
        panel.addAccessoryController(accessory)
        Self.running.append(self)
        if let window {
            operation.runModal(for: window, delegate: self,
                               didRun: #selector(printOperationDidRun(_:success:contextInfo:)), contextInfo: nil)
        } else {
            operation.run()
            finish()
        }
    }

    @objc nonisolated func printOperationDidRun(_ operation: NSPrintOperation, success: Bool,
                                                contextInfo: UnsafeMutableRawPointer?) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            if success { self.tellNotDrawn(on: self.hostWindow) }
            self.finish()
        }
    }

    /// The job is over, however it ended: the copies are gone from the disk.
    func finish() {
        work?.cancel()
        spool?.close()
        Self.running.removeAll { $0 === self }
    }
}

// MARK: - Getting photos ready

/// The wait before the print panel. Pure.
enum PrintWait {
    /// Under this nothing is shown.
    static let sheetDelay: Duration = .milliseconds(300)
    /// The limit is per photo: when no photo has finished for this long, the
    /// job stops with a message.
    /// The clock restarts each time a photo finishes (loaded or failed).
    static let timeout: Duration = .seconds(60)

    /// Time since the last photo finished (or since the start). Pure.
    struct Clock {
        private var progressAt: ContinuousClock.Instant
        private var lastDone = 0
        init(start: ContinuousClock.Instant) { progressAt = start }
        mutating func sinceProgress(done: Int, now: ContinuousClock.Instant) -> Duration {
            if done != lastDone { lastDone = done; progressAt = now }
            return now - progressAt
        }
    }

    enum Step: Equatable { case wait, showSheet, ready, timedOut, cancel }

    /// `elapsed`: since the wait began (the 300 ms sheet delay). `sinceProgress`:
    /// since the last photo finished (the 60 s limit).
    static func decide(elapsed: Duration, sinceProgress: Duration, done: Int, total: Int,
                       sheetShown: Bool, cancelled: Bool) -> Step {
        if cancelled { return .cancel }
        if done >= total { return .ready }
        if sinceProgress >= timeout { return .timedOut }
        if !sheetShown, elapsed >= sheetDelay { return .showSheet }
        return .wait
    }

    static let title = "Getting photos ready"
    /// "3 of 12 photos".
    static func progress(done: Int, total: Int) -> String {
        "\(min(done, total)) of \(total) \(total == 1 ? "photo" : "photos")"
    }

    /// Before the panel: the photos that can't be read, by name.
    static func unreadable(_ names: [String], total: Int) -> (message: String, information: String) {
        let message = names.count == 1 ? "“\(names[0])” can't be read." : "\(names.count) of \(total) photos can't be read."
        var lines: [String] = []
        if names.count > 1 {
            let shown = names.prefix(10).map { "“\($0)”" }.joined(separator: ", ")
            lines.append(shown + (names.count > 10 ? " and \(names.count - 10) more" : "") + ".")
        }
        if names.count == total {
            lines.append("Nothing is printed.")
        } else {
            lines.append(names.count == 1 ? "It can't be printed." : "They can't be printed.")
        }
        return (message, lines.joined(separator: " "))
    }

    /// Before the panel: the copies can't be written.
    static func stopped(_ failure: PrintSpool.Failure, photos: Int) -> (message: String, information: String) {
        let reason = switch failure {
        case .noRoom: "There isn't enough free space on this Mac's disk. Free up some space\(photos > 1 ? ", or print fewer photos at a time" : "")."
        case .timedOut: "Reading them took too long. Check that the disk or network share they are on is still connected."
        case .cannotWrite, .closed: "Shrike couldn't write its temporary file."
        }
        return ("The photos couldn't be made ready for printing.", reason + " Nothing is printed.")
    }

    static func notPrintedLine(_ n: Int) -> String? {
        guard n > 0 else { return nil }
        return n == 1 ? "1 photo couldn't be printed." : "\(n) photos couldn't be printed."
    }
}

/// The "Getting photos ready" sheet: a determinate bar, "3 of 12 photos", Cancel.
@MainActor
final class PrintPrepSheet {
    private let alert: NSAlert
    private let bar = NSProgressIndicator(frame: NSRect(x: 0, y: 22, width: 260, height: 16))
    private let line = NSTextField(labelWithString: "")
    private let total: Int
    private weak var parent: NSWindow?
    private(set) var cancelled = false

    init(on window: NSWindow, total: Int) {
        self.total = total
        parent = window
        alert = ShrikeAlert.make(message: PrintWait.title, style: .informational, buttons: [.cancel()])
        // Only temporary copies are written meanwhile, and they go away with
        // Shrike: the sheet must not hold ⌘Q back.
        alert.window.preventsApplicationTerminationWhenModal = false
        bar.isIndeterminate = false
        bar.minValue = 0
        bar.maxValue = Double(max(1, total))
        line.frame = NSRect(x: 0, y: 0, width: 260, height: 16)
        line.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        line.textColor = .secondaryLabelColor
        let box = NSView(frame: NSRect(x: 0, y: 0, width: 260, height: 40))
        box.addSubview(bar)
        box.addSubview(line)
        alert.accessoryView = box
        update(done: 0)
        // The alert's own informative text is empty here: VoiceOver must not stop on it.
        alert.layout()
        if let content = alert.window.contentView { Self.hideEmptyTexts(in: content, keeping: line) }
        alert.beginSheetModal(for: window) { [weak self] response in
            MainActor.assumeIsolated {
                if response != .stop { self?.cancelled = true }
            }
        }
    }

    /// Hides empty, non-editable text fields under `view` (out of the accessibility tree).
    static func hideEmptyTexts(in view: NSView, keeping kept: NSView) {
        for sub in view.subviews {
            if sub !== kept, let field = sub as? NSTextField, !field.isEditable, field.stringValue.isEmpty {
                field.isHidden = true   // an empty field draws nothing; hidden, VoiceOver skips it
            }
            hideEmptyTexts(in: sub, keeping: kept)
        }
    }

    func update(done: Int) {
        bar.doubleValue = Double(min(done, total))
        line.stringValue = PrintWait.progress(done: done, total: total)
    }

    func close() {
        guard alert.window.isVisible, let parent else { return }
        parent.endSheet(alert.window, returnCode: .stop)
    }
}

// MARK: - Entry points

extension ViewerWindow {
    /// File ▸ Print…: the shown photo.
    func printDisplayed() {
        guard let url = displayedItem?.group.primary else { return }
        flushPendingOrientation()
        PrintController.start(urls: [url], window: self)
    }
}

extension BrowserWindowController {
    /// File ▸ Print…: the selection, one photo per page, in grid order.
    func printSelection() {
        let urls = contentController.selectedItems.map(\.group.primary)
        flushPendingOrientation()
        PrintController.start(urls: urls, window: window)
    }
}

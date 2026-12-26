//
//  PrintSpoolTests.swift
//  ShrikeUITests
//
//  A print job draws from compact copies made before the panel opens. The
//  copies look like the photos, no page comes out empty, and nothing of them
//  stays on the disk. Jobs run without a panel into a PDF file.
//

import XCTest
import os
import AppKit
import CoreImage
import ImageIO
import UniformTypeIdentifiers
@testable import ShrikeUI
@testable import ShrikeCore
import ShrikeIO

@MainActor
final class PrintSpoolTests: XCTestCase {

    private var dir: URL!
    private var temp: URL!

    override func setUp() async throws {
        dir = TestScratch.directory.appendingPathComponent("print-spool-\(UUID().uuidString)", isDirectory: true)
        temp = dir.appendingPathComponent("temp", isDirectory: true)
        try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        OutputDecoder.decodeHook = nil
        try? FileManager.default.removeItem(at: dir)
    }

    // MARK: Helpers

    private let srgb = CGColorSpace(name: CGColorSpace.sRGB)!

    private func context(_ width: Int, _ height: Int, _ space: CGColorSpace, bits: Int = 8, alpha: Bool = false) throws -> CGContext {
        let info: CGImageAlphaInfo = space.model == .rgb ? (alpha ? .premultipliedLast : .noneSkipLast) : .none
        return try XCTUnwrap(CGContext(data: nil, width: width, height: height, bitsPerComponent: bits, bytesPerRow: 0, space: space,
                                       bitmapInfo: info.rawValue | (bits == 16 ? CGBitmapInfo.byteOrder16Little.rawValue : 0)))
    }

    /// Photo-like: a soft gradient, sharp coloured edges and fine brightness
    /// noise, in `space`.
    private func scene(_ width: Int, _ height: Int, _ space: CGColorSpace, bits: Int = 8, alpha: Bool = false) throws -> CGImage {
        let box = CGRect(x: 0, y: 0, width: width, height: height)
        let noise = CIFilter(name: "CIRandomGenerator")!.outputImage!.applyingFilter("CIColorMatrix", parameters: [
            "inputRVector": CIVector(x: 0.04), "inputGVector": CIVector(x: 0.04), "inputBVector": CIVector(x: 0.04),
            "inputAVector": CIVector(x: 0), "inputBiasVector": CIVector(x: 0, y: 0, z: 0, w: 1)])
        let gradient = CIFilter(name: "CILinearGradient", parameters: [
            "inputPoint0": CIVector(x: 0, y: 0), "inputPoint1": CIVector(x: CGFloat(width), y: CGFloat(height)),
            "inputColor0": CIColor(red: 0.1, green: 0.2, blue: 0.45), "inputColor1": CIColor(red: 0.85, green: 0.7, blue: 0.3)])!.outputImage!
        let edges = CIFilter(name: "CICheckerboardGenerator", parameters: [
            "inputWidth": 70, "inputColor0": CIColor(red: 0.8, green: 0.1, blue: 0.1, alpha: 0.3),
            "inputColor1": CIColor(red: 0, green: 0.5, blue: 0.2, alpha: 0.05)])!.outputImage!.transformed(by: CGAffineTransform(rotationAngle: 0.3))
        let picture = noise.applyingFilter("CIAdditionCompositing", parameters: ["inputBackgroundImage": edges.composited(over: gradient)])
        let drawn = try XCTUnwrap(CIContext().createCGImage(picture, from: box, format: .RGBA16, colorSpace: srgb))
        let ctx = try context(width, height, space, bits: bits, alpha: alpha)
        if alpha { ctx.setAlpha(0.6) }
        ctx.draw(drawn, in: box)
        return try XCTUnwrap(ctx.makeImage())
    }

    private func write(_ image: CGImage, _ name: String, _ type: UTType = .png, orientation: Int? = nil) throws -> URL {
        let url = dir.appendingPathComponent(name)
        let dest = try XCTUnwrap(CGImageDestinationCreateWithURL(url as CFURL, type.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(dest, image, orientation.map { [kCGImagePropertyOrientation: $0] as CFDictionary })
        XCTAssertTrue(CGImageDestinationFinalize(dest))
        return url
    }

    /// Page `index` is grey level 40 + 15 * index, so a missing or repeated page shows.
    private func level(_ index: Int) -> Int { 40 + 15 * index }

    private func greys(_ count: Int, width: Int = 1200, height: Int = 800) throws -> [PrintPage] {
        try (0..<count).map { index in
            let ctx = try context(width, height, srgb)
            let grey = CGFloat(level(index)) / 255
            ctx.setFillColor(CGColor(srgbRed: grey, green: grey, blue: grey, alpha: 1))
            ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
            return PrintPage.read(try write(ctx.makeImage()!, "p\(index).png"))
        }
    }

    private func job(_ pages: [PrintPage], scaling: PrintSettings.Scaling = .fit) -> PrintController {
        let info = NSPrintInfo()
        info.paperSize = NSSize(width: 595, height: 842)
        let store = PrintSettingsStore(defaults: makeTestDefaults())
        store.update { $0.scaling = scaling }
        return PrintController(pages: pages, printInfo: info, settingsStore: store)
    }

    private func start(_ job: PrintController, free: Int64? = nil) {
        let temp = temp!
        job.startPreparing(makeSpool: { try PrintSpool(photos: $0, folder: temp, freeSpace: { free ?? PrintSpool.freeSpace(of: $0) }) })
    }

    private func getReady(_ job: PrintController, line: UInt = #line) async {
        start(job)
        let ready = await job.prepare(on: nil)
        let settled = await job.settle(ask: { message, _, _ in XCTFail("asked: \(message)", line: line); return nil })
        XCTAssertTrue(ready && settled, line: line)
    }

    /// Prints the whole job in one go on the main thread, as the panel's
    /// Print does.
    private func print(_ job: PrintController) throws -> CGPDFDocument {
        let url = dir.appendingPathComponent("out-\(UUID().uuidString).pdf")
        let info = job.printInfo
        info.jobDisposition = .save
        info.dictionary()[NSPrintInfo.AttributeKey.jobSavingURL] = url
        let operation = NSPrintOperation(view: job.view, printInfo: info)
        operation.showsPrintPanel = false
        operation.showsProgressPanel = false
        operation.canSpawnSeparateThread = false
        XCTAssertTrue(operation.run())
        return try XCTUnwrap(CGPDFDocument(url as CFURL))
    }

    /// 8-bit Display P3 pixels of a page, transparent parts white.
    private func raster(_ page: CGPDFPage, ppi: CGFloat) throws -> (bytes: [UInt8], width: Int) {
        let box = page.getBoxRect(.mediaBox)
        let width = Int(box.width / 72 * ppi), height = Int(box.height / 72 * ppi)
        let ctx = try context(width, height, CGColorSpace(name: CGColorSpace.displayP3)!)
        ctx.setFillColor(CGColor(gray: 1, alpha: 1)); ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        ctx.scaleBy(x: ppi / 72, y: ppi / 72)
        ctx.interpolationQuality = .high
        ctx.drawPDFPage(page)
        return (Array(UnsafeRawBufferPointer(start: ctx.data!, count: ctx.bytesPerRow * height)), ctx.bytesPerRow / 4)
    }

    private func middle(_ page: CGPDFPage) throws -> Int {
        let (bytes, width) = try raster(page, ppi: 20)
        return Int(bytes[(bytes.count / 4 / width / 2 * width + width / 2) * 4])
    }

    private func difference(_ a: [UInt8], _ b: [UInt8]) -> (psnr: Double, worst: Int) {
        XCTAssertEqual(a.count, b.count)
        var squares = 0.0, worst = 0, n = 0
        for i in 0..<min(a.count, b.count) where i % 4 != 3 {
            let e = abs(Int(a[i]) - Int(b[i]))
            squares += Double(e * e); worst = max(worst, e); n += 1
        }
        return (squares == 0 ? 99 : 10 * log10(255 * 255 * Double(n) / squares), worst)
    }

    // MARK: Every page

    func testALongJobPrintsEveryPage() async throws {
        let job = job(try greys(12))
        await getReady(job)
        XCTAssertEqual(job.preparation.doneCount, 12, "all of them before the panel")
        // The originals are not needed any more.
        for page in job.pages { try FileManager.default.removeItem(at: page.url) }
        let pdf = try print(job)
        XCTAssertEqual(pdf.numberOfPages, 12)
        for index in 0..<12 {
            XCTAssertEqual(Double(try middle(pdf.page(at: index + 1)!)), Double(level(index)), accuracy: 3, "page \(index + 1)")
        }
        job.finish()
    }

    func testPagesPrintUpright() async throws {
        let ctx = try context(400, 600, srgb)
        ctx.setFillColor(CGColor(srgbRed: 0, green: 0, blue: 1, alpha: 1)); ctx.fill(CGRect(x: 0, y: 0, width: 400, height: 600))
        ctx.setFillColor(CGColor(srgbRed: 1, green: 0, blue: 0, alpha: 1)); ctx.fill(CGRect(x: 0, y: 300, width: 200, height: 300))
        let job = job([PrintPage.read(try write(ctx.makeImage()!, "corner.png"))])   // top left red
        await getReady(job)
        let (bytes, width) = try raster(try print(job).page(at: 1)!, ppi: 20)
        let height = bytes.count / 4 / width
        func isRed(_ x: Double, _ y: Double) -> Bool {
            let at = (Int(y * Double(height)) * width + Int(x * Double(width))) * 4
            return bytes[at] > 180 && bytes[at + 2] < 80
        }
        XCTAssertEqual([isRed(0.25, 0.25), isRed(0.75, 0.25), isRed(0.25, 0.75), isRed(0.75, 0.75)], [true, false, false, false])
        job.finish()
    }

    // MARK: Turned photos

    /// Width / height of the photo on a page (the page around it is white).
    private func shape(_ page: CGPDFPage) throws -> Double {
        let (bytes, width) = try raster(page, ppi: 72)
        let height = bytes.count / 4 / width
        var xs = Set<Int>(), ys = Set<Int>()
        let shown = Int(page.getBoxRect(.mediaBox).width)   // a row may be padded
        for y in 0..<height { for x in 0..<shown where bytes[(y * width + x) * 4] < 200 { xs.insert(x); ys.insert(y) } }
        return Double(xs.count) / Double(max(1, ys.count))
    }

    /// The header can be older than the picture (a turn written in between,
    /// another app, some RAW files): the picture decides.
    func testThePictureNotTheHeaderDecidesTheShape() async throws {
        let page = try greys(1, width: 900, height: 600)[0]
        let wrong = PrintPage(url: page.url, name: page.name, pixelSize: CGSize(width: 600, height: 900), dpi: nil)
        let job = job([wrong])
        await getReady(job)
        XCTAssertEqual(job.pages[0].pixelSize, CGSize(width: 900, height: 600))
        XCTAssertEqual(try shape(try print(job).page(at: 1)!), 1.5, accuracy: 0.02, "not stretched")
        job.finish()
    }

    /// Rotate, then Print at once: the turned photos print, not stretched.
    func testRotateThenPrintPrintsTheTurnedPhotos() async throws {
        let photos = dir.appendingPathComponent("photos", isDirectory: true)
        try FileManager.default.createDirectory(at: photos, withIntermediateDirectories: true)
        for index in 0..<4 {
            let ctx = try context(900, 600, srgb)
            ctx.setFillColor(CGColor(srgbRed: 0.3, green: 0.3, blue: 0.3, alpha: 1)); ctx.fill(CGRect(x: 0, y: 0, width: 900, height: 600))
            _ = try write(ctx.makeImage()!, "photos/r\(index).jpg", .jpeg)
        }
        ViewerWindow.orientationWriteDelay = .seconds(60)   // only an early write can turn them
        PrintController.presentsPanels = false
        defer { ViewerWindow.orientationWriteDelay = .milliseconds(500); PrintController.presentsPanels = true }
        var services = ShrikeServices.makeDefault()
        services.backupStore = BackupStore(root: dir.appendingPathComponent("Backups", isDirectory: true))
        let browser = BrowserWindowController(services: services, initialFolder: photos)
        defer { browser.close() }
        func wait(_ condition: () -> Bool) async -> Bool {
            let end = Date().addingTimeInterval(8)
            while Date() < end { if condition() { return true }; try? await Task.sleep(for: .milliseconds(10)) }
            return condition()
        }
        let listed = await wait { browser.contentController.visibleItems.count == 4 }
        XCTAssertTrue(listed)
        browser.contentController.selectAll()
        let before = PrintController.lastForTesting
        browser.perform(.rotateRight)
        browser.perform(.print)
        let made = await wait { PrintController.lastForTesting !== before && PrintController.lastForTesting != nil }
        XCTAssertTrue(made)
        let job = try XCTUnwrap(PrintController.lastForTesting)
        _ = await job.prepare(on: nil)
        _ = await job.settle(ask: { message, _, _ in XCTFail(message); return nil })
        let pdf = try print(job)
        XCTAssertEqual(pdf.numberOfPages, 4)
        for number in 1...4 { XCTAssertEqual(try shape(pdf.page(at: number)!), 2.0 / 3, accuracy: 0.02, "page \(number)") }
        job.finish()
    }

    // MARK: Unreadable photos

    func testAnUnreadablePhotoIsNamedBeforePrintingAndLeftOut() async throws {
        var pages = try greys(3)
        let broken = dir.appendingPathComponent("broken.jpg")
        try Data("not a jpeg".utf8).write(to: broken)
        pages.insert(PrintPage.read(broken), at: 1)
        for answer in [0, 1] {
            let job = job(pages)
            start(job)
            _ = await job.prepare(on: nil)
            var asked = ""
            let goes = await job.settle(ask: { message, _, buttons in
                asked = message
                XCTAssertEqual(buttons.map(\.title), ["Cancel", "Print the Other 3 Photos"])
                return answer
            })
            XCTAssertEqual(asked, "“broken.jpg” can't be read.")
            XCTAssertEqual(goes, answer == 1)
            if goes {
                let pdf = try print(job)
                XCTAssertEqual(try (1...pdf.numberOfPages).map { try middle(pdf.page(at: $0)!) }.map { Double($0 - 40) / 15 }.map { $0.rounded() },
                               [0, 1, 2], "three photos, no empty page")
            }
            job.finish()
        }
    }

    func testNothingReadableOpensNoPanel() async throws {
        let broken = dir.appendingPathComponent("broken.jpg")
        try Data("not a jpeg".utf8).write(to: broken)
        let job = job([PrintPage.read(broken)])
        start(job)
        _ = await job.prepare(on: nil)
        var buttons: [String] = []
        let goes = await job.settle(ask: { _, _, all in buttons = all.map(\.title); return 0 })
        XCTAssertFalse(goes)
        XCTAssertEqual(buttons, ["OK"])
        job.finish()
    }

    // MARK: Nothing stays behind

    private var entries: [String] { (try? FileManager.default.contentsOfDirectory(atPath: temp.path)) ?? ["?"] }

    /// The file has no name while the job runs, so a crash or a forced quit
    /// can't leave it either: the system frees a file without a name when
    /// the last app that has it open ends.
    func testTheCopiesHaveNoNameAndGoWithTheJob() async throws {
        let job = job(try greys(3))
        start(job)
        XCTAssertEqual(entries, [], "no name from the start")
        _ = await job.prepare(on: nil)
        _ = await job.settle(ask: { _, _, _ in nil })
        let spool = try XCTUnwrap(job.spool)
        let status = try XCTUnwrap(spool.fileStatusForTesting)
        XCTAssertEqual(status.names, 0, "no name anywhere on the disk")
        XCTAssertEqual(status.mode, 0o600, "this user only")
        XCTAssertGreaterThan(status.bytes, 0)
        XCTAssertEqual(entries, [])
        _ = try print(job)
        XCTAssertNotNil(spool.fileStatusForTesting)
        job.finish()
        XCTAssertNil(spool.fileStatusForTesting, "closed, and it has no name: nothing holds it any more")
        XCTAssertNil(job.view.photo(0))
        XCTAssertEqual(entries, [])
    }

    /// A child process that is killed while it holds such a file leaves
    /// nothing: the same calls as `PrintSpool.init`, ended by SIGKILL.
    func testAKilledProcessLeavesNothing() throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/perl")
        process.arguments = ["-MFcntl", "-e", """
            sysopen(F, "$ARGV[0]/shrike-print-x", O_RDWR|O_CREAT|O_EXCL, 0600) or die; unlink "$ARGV[0]/shrike-print-x" or die;
            syswrite(F, "x" x 1000000); $| = 1; print "ready\\n"; sleep 60;
            """, temp.path]
        let pipe = Pipe()
        process.standardOutput = pipe
        try process.run()
        XCTAssertEqual(String(data: pipe.fileHandleForReading.readData(ofLength: 6), encoding: .utf8), "ready\n")
        XCTAssertEqual(entries, [])
        kill(process.processIdentifier, SIGKILL)
        process.waitUntilExit()
        XCTAssertEqual(process.terminationReason, .uncaughtSignal)
        XCTAssertEqual(entries, [])
    }

    /// Cancel while photos are still being decoded: a late one is not written.
    func testCancelInTheMiddleFreesTheFile() async throws {
        let job = job(try greys(6))
        let gate = DispatchSemaphore(value: 0)
        OutputDecoder.decodeHook = { _ in gate.wait(); gate.signal() }
        start(job)
        let spool = try XCTUnwrap(job.spool)
        job.finish()
        XCTAssertNil(spool.fileStatusForTesting)
        gate.signal()
        await job.waitForPreparation()
        XCTAssertEqual(job.preparation.doneCount, 0, "cancelled is not unreadable")
        XCTAssertNil(job.preparation.failure)
        XCTAssertThrowsError(try spool.append(Data([1]), sourceSize: .zero)) { XCTAssertEqual($0 as? PrintSpool.Failure, .closed) }
        XCTAssertEqual(entries, [])
    }

    func testAFullDiskStopsTheJobWithAPlainMessage() async throws {
        let job = job(try greys(4))
        start(job, free: 400_000_000)   // the reserve for four photos
        let ready = await job.prepare(on: nil)
        XCTAssertTrue(ready)
        var asked: [String] = []
        let goes = await job.settle(ask: { message, information, buttons in
            asked = [message, information] + buttons.map(\.title)
            return 0
        })
        XCTAssertFalse(goes, "no half job")
        XCTAssertEqual(asked.first, "The photos couldn't be made ready for printing.")
        XCTAssertTrue(asked[1].contains("There isn't enough free space"), asked[1])
        XCTAssertEqual(asked.last, "OK")
        let spool = try XCTUnwrap(job.spool)
        job.finish()
        XCTAssertNil(spool.fileStatusForTesting)
        XCTAssertEqual(entries, [])
    }

    /// A share that went away: a message about that, not "can't be read".
    func testATimeoutStopsTheJobAndBlamesNoPhoto() async throws {
        let job = job(try greys(2))
        job.preparation.fail(.timedOut)
        let ready = await job.prepare(on: nil)
        XCTAssertTrue(ready)
        var asked: [String] = []
        let goes = await job.settle(ask: { message, information, _ in asked = [message, information]; return 0 })
        XCTAssertFalse(goes)
        XCTAssertTrue(asked[1].hasPrefix("Reading them took too long."), asked[1])
        job.finish()
    }

    func testRoomForOnePhotoOnANearlyFullMac() async throws {
        XCTAssertEqual(PrintSpool.reserve(photos: 1), 100_000_000)
        XCTAssertEqual(PrintSpool.reserve(photos: 500), 1_000_000_000)
        let fits = job(try greys(1))
        start(fits, free: 150_000_000)
        _ = await fits.prepare(on: nil)
        XCTAssertNil(fits.preparation.failure)
        fits.finish()
        XCTAssertTrue(PrintWait.stopped(.noRoom, photos: 4).information.contains("print fewer photos"))
        XCTAssertFalse(PrintWait.stopped(.noRoom, photos: 1).information.contains("fewer"), "one can't be fewer")
    }

    /// What macOS can free counts, as Finder shows it.
    func testFreeSpaceCountsWhatMacOSCanFree() throws {
        let important = try temp.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]).volumeAvailableCapacityForImportantUsage ?? 0
        XCTAssertGreaterThanOrEqual(Double(PrintSpool.freeSpace(of: temp)), Double(important) * 0.95)
        XCTAssertGreaterThan(PrintSpool.freeSpace(of: temp), 0)
    }

    // MARK: Quality

    /// Only the loss of the copy itself, per kind of photo.
    func testCopiesKeepProfileDepthAndColours() throws {
        let unnamed = try XCTUnwrap(CGColorSpace(
            calibratedRGBWhitePoint: [0.9505, 1, 1.089], blackPoint: nil, gamma: [2.2, 2.2, 2.2],
            matrix: [0.4124, 0.2126, 0.0193, 0.3576, 0.7152, 0.1192, 0.1805, 0.0722, 0.9505]))
        let cases: [(String, CGColorSpace, Int, UTType)] = [
            ("sRGB", srgb, 8, .jpeg), ("P3", CGColorSpace(name: CGColorSpace.displayP3)!, 8, .jpeg),
            ("unnamed", unnamed, 8, .jpeg), ("grey", CGColorSpace(name: CGColorSpace.genericGrayGamma2_2)!, 8, .jpeg),
            ("CMYK", CGColorSpace(name: CGColorSpace.genericCMYK)!, 8, .jpeg),
            ("ProPhoto 16", CGColorSpace(name: CGColorSpace.rommrgb)!, 16, .heic),
            ("grey 16", CGColorSpace(name: CGColorSpace.genericGrayGamma2_2)!, 16, .tiff)]
        for (name, space, bits, type) in cases {
            let photo = try scene(900, 600, space, bits: bits)
            let flat = try XCTUnwrap(PrintCopy.flattened(photo, longEdge: .max), name)
            XCTAssertTrue(flat === photo, "\(name): nothing to change")
            let data = try XCTUnwrap(PrintCopy.encode(flat), name)
            let source = try XCTUnwrap(CGImageSourceCreateWithData(data as CFData, nil))
            // A Mac without the 10-bit encoder stores TIFF instead.
            let stored = CGImageSourceGetType(source) as String?
            XCTAssertTrue(stored == type.identifier || (type == .heic && stored == UTType.tiff.identifier), "\(name): \(stored ?? "?")")
            let back = try XCTUnwrap(PrintCopy.image(from: data), name)
            XCTAssertEqual(back.colorSpace?.model, space.model, name)
            XCTAssertGreaterThanOrEqual(back.bitsPerComponent, min(bits, 10), name)
            if let icc = space.copyICCData() { XCTAssertEqual(back.colorSpace?.copyICCData(), icc, "\(name): the same profile") }
            // Same numbers, compared in 16 bits.
            func words(_ image: CGImage) throws -> [UInt16] {
                let ctx = try context(900, 600, space, bits: 16)
                ctx.draw(image, in: CGRect(x: 0, y: 0, width: 900, height: 600))
                return Array(UnsafeRawBufferPointer(start: ctx.data!, count: ctx.bytesPerRow * 600).bindMemory(to: UInt16.self))
            }
            let worst = zip(try words(photo), try words(back)).map { abs(Int($0) - Int($1)) }.max() ?? .max
            NSLog("PRINTCOPY %@ worst %.2f of 255", name, Double(worst) / 257)
            XCTAssertLessThanOrEqual(Double(worst) / 257, bits == 8 ? 10 : 1.5, name)
        }
    }

    /// A whole page against the old way (the decoded photo drawn as it is),
    /// both at the printer's 360 pixels per inch.
    func testAPageLooksLikeTheOldOne() async throws {
        let small = CGSize(width: 2400, height: 1600)
        for (name, image) in [("photo", try scene(Int(small.width), Int(small.height), CGColorSpace(name: CGColorSpace.displayP3)!)),
                              ("transparent", try scene(1200, 800, srgb, alpha: true)),
                              ("16-bit", try scene(1200, 800, CGColorSpace(name: CGColorSpace.adobeRGB1998)!, bits: 16))] {
            let url = try write(image, "\(name).png")
            let job = job([PrintPage.read(url)])
            await getReady(job)
            let new = try raster(try print(job).page(at: 1)!, ppi: 360)
            let decoded = try await OutputDecoder.decode(url: url)
            job.view.photo = { _ in decoded }
            let old = try raster(try print(job).page(at: 1)!, ppi: 360)
            let (psnr, worst) = difference(new.bytes, old.bytes)
            NSLog("PRINTPAGE %@ %.1f dB, worst %d of 255", name, psnr, worst)
            XCTAssertGreaterThan(psnr, 45, name)
            XCTAssertLessThanOrEqual(worst, 12, name)
            job.finish()
        }
    }

    /// The JPEG data goes into the print job as it is: small and quick.
    func testThePrintJobTakesTheJPEGAsItIs() async throws {
        let job = job([PrintPage.read(try write(try scene(3000, 2000, srgb), "a.jpg", .jpeg))])
        await getReady(job)
        let spool = try XCTUnwrap(job.spool).size
        let pdf = try print(job)
        XCTAssertEqual(pdf.numberOfPages, 1)
        let bytes = try FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.fileSizeKey])
            .filter { $0.pathExtension == "pdf" }.compactMap { try $0.resourceValues(forKeys: [.fileSizeKey]).fileSize }.max() ?? 0
        XCTAssertLessThan(Double(bytes), Double(spool) * 1.2 + 200_000, "\(bytes) of PDF for a copy of \(spool)")
        job.finish()
    }

    /// A JPEG goes into a PDF with everything in it, so the place and the
    /// names in the original must not be in the copy.
    func testASavedPDFDoesNotCarryThePhotosData() async throws {
        let url = dir.appendingPathComponent("tagged.jpg")
        let dest = try XCTUnwrap(CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil))
        let tags: [CFString: Any] = [kCGImagePropertyTIFFDictionary: [kCGImagePropertyTIFFArtist: "ARTISTMARK"],
                                     kCGImagePropertyGPSDictionary: [kCGImagePropertyGPSLatitude: 45.5, kCGImagePropertyGPSLatitudeRef: "N"] as [CFString: Any]]
        CGImageDestinationAddImage(dest, try scene(600, 400, srgb), tags as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(dest))
        let mark = Data("ARTISTMARK".utf8)
        XCTAssertNotNil(try Data(contentsOf: url).range(of: mark), "the original has it")
        let job = job([PrintPage.read(url)])
        await getReady(job)
        _ = try print(job)
        let pdf = try XCTUnwrap(FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil).first { $0.pathExtension == "pdf" })
        XCTAssertNil(try Data(contentsOf: pdf).range(of: mark))
        // Control: the original drawn directly does put it into the PDF.
        let original = try XCTUnwrap(PrintCopy.image(from: try Data(contentsOf: url)))
        let direct = NSMutableData()
        var box = CGRect(x: 0, y: 0, width: 300, height: 200)
        let context = try XCTUnwrap(CGContext(consumer: try XCTUnwrap(CGDataConsumer(data: direct)), mediaBox: &box, nil))
        context.beginPDFPage(nil); context.draw(original, in: box); context.endPDFPage(); context.closePDF()
        XCTAssertNotNil((direct as Data).range(of: mark), "why the copy must not have it")
        let decoded = try await OutputDecoder.decode(url: url)
        let copy = try XCTUnwrap(PrintCopy.encode(try XCTUnwrap(PrintCopy.flattened(decoded, longEdge: .max))))
        let props = CGImageSourceCopyPropertiesAtIndex(try XCTUnwrap(CGImageSourceCreateWithData(copy as CFData, nil)), 0, nil) as? [CFString: Any]
        XCTAssertNil(props?[kCGImagePropertyGPSDictionary], "no place in the copy")
        job.finish()
    }

    // MARK: Paper and scaling

    func testTheSizeDoesNotDependOnThePanel() {
        let a4 = CGSize(width: 595, height: 842)
        func edge(_ w: CGFloat, _ h: CGFloat, _ scaling: PrintSettings.Scaling = .fit, paper: CGSize? = nil) -> Int {
            PrintSizing.longEdge(pixelSize: CGSize(width: w, height: h), scaling: scaling, paper: paper ?? a4)
        }
        XCTAssertEqual(edge(6000, 4000), .max, "24 megapixels: every pixel")
        XCTAssertEqual(edge(8192, 5464), .max, "45 megapixels too")
        XCTAssertEqual(edge(11648, 8736), 8420, "100 megapixels: A2 at 360 per inch")
        XCTAssertEqual(edge(4000, 6000), edge(6000, 4000))
        XCTAssertEqual(edge(11648, 8736, .fill), edge(11648, 8736), "Fit and Fill keep the same")
        XCTAssertEqual(edge(11648, 8736, .actual), .max)
        XCTAssertEqual(edge(11648, 8736, paper: CGSize(width: 1684, height: 2384)), .max, "A1 chosen before")
        XCTAssertEqual(edge(40_000, 1000), .max, "a thin panorama has nothing to spare")
    }

    /// Another scaling and paper after the copies were made: same place on
    /// the page as before, drawn from the same copy.
    func testAnotherScalingAndPaperNeedNoNewWork() async throws {
        let job = job([PrintPage.read(try write(try scene(1200, 800, srgb), "a.png"))])
        await getReady(job)
        try FileManager.default.removeItem(at: job.pages[0].url)
        let decodes = OSAllocatedUnfairLock(initialState: 0)
        OutputDecoder.decodeHook = { _ in decodes.withLock { $0 += 1 } }
        for scaling in [PrintSettings.Scaling.fill, .actual, .fit] {
            job.accessory.model.scaling = scaling
            for paper in [NSSize(width: 842, height: 1191), NSSize(width: 595, height: 842)] {
                job.printInfo.paperSize = paper
                XCTAssertNotEqual(try middle(try print(job).page(at: 1)!), 255, "\(scaling) on \(paper)")
            }
        }
        job.accessory.model.scaling = .actual
        XCTAssertEqual(try XCTUnwrap(job.view.imageRect(forPage: 0)).width, 288, accuracy: 0.5, "1200 px at 300 per inch")
        XCTAssertEqual(decodes.withLock { $0 }, 0)
        job.finish()
    }

    /// Print pressed while the photo is on its way to another folder: it is
    /// printed from there.
    func testAPhotoThatIsBeingMovedIsPrintedFromItsNewPlace() async throws {
        PrintController.presentsPanels = false
        defer { PrintController.presentsPanels = true }
        let root = TestScratch.directory.appendingPathComponent("print-moved-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let from = root.appendingPathComponent("Card/a.jpg"), to = root.appendingPathComponent("Photos/a.jpg")
        for url in [from, to] { try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true) }
        _ = try SaveFlowTests.writeImage(from, type: .jpeg)
        let onItsWay = OrientationWrites.Gate(), before = PrintController.lastForTesting
        let moving = OrientationWrites.fileWork(.move, [from], planned: [(from, to)], after: nil) { entry in
            await onItsWay.wait()
            try? FileManager.default.moveItem(at: from, to: to)
            await entry.went([(from, to)])
        }
        PrintController.start(urls: [from], window: nil)
        onItsWay.open()
        await moving.value
        let deadline = Date().addingTimeInterval(8)
        while PrintController.lastForTesting === before, Date() < deadline { try await Task.sleep(for: .milliseconds(5)) }
        let job = try XCTUnwrap(PrintController.lastForTesting)
        XCTAssertFalse(job === before)
        XCTAssertEqual(job.pages.map(\.url), [to])
        XCTAssertNotNil(job.pages[0].pixelSize)
        _ = await job.prepare(on: nil)
        job.finish()
    }
}

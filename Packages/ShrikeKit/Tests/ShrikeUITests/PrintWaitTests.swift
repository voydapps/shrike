//
//  PrintWaitTests.swift
//  ShrikeUITests
//
//  E-1, spec 28 §17.6: the wait before the print panel. Window-free.
//

import XCTest
@testable import ShrikeUI

final class PrintWaitTests: XCTestCase {

    func testNothingShowsUnder300ms() {
        XCTAssertEqual(PrintWait.decide(elapsed: .milliseconds(299), sinceProgress: .milliseconds(299), done: 0, total: 12, sheetShown: false, cancelled: false), .wait)
        XCTAssertEqual(PrintWait.decide(elapsed: .milliseconds(100), sinceProgress: .milliseconds(100), done: 12, total: 12, sheetShown: false, cancelled: false), .ready)
    }

    func testSheetAfter300msOnlyOnce() {
        XCTAssertEqual(PrintWait.decide(elapsed: .milliseconds(300), sinceProgress: .milliseconds(300), done: 3, total: 12, sheetShown: false, cancelled: false), .showSheet)
        XCTAssertEqual(PrintWait.decide(elapsed: .seconds(2), sinceProgress: .seconds(2), done: 3, total: 12, sheetShown: true, cancelled: false), .wait)
    }

    func testCancelWinsAndTimeoutEndsTheWait() {
        XCTAssertEqual(PrintWait.decide(elapsed: .seconds(2), sinceProgress: .seconds(2), done: 3, total: 12, sheetShown: true, cancelled: true), .cancel)
        XCTAssertEqual(PrintWait.decide(elapsed: .seconds(60), sinceProgress: .seconds(60), done: 11, total: 12, sheetShown: true, cancelled: false), .timedOut)
    }

    /// The 60 s limit is per photo: a long selection that keeps loading never
    /// times out, a stall of 60 s does.
    func testTimeoutRestartsWhenAPhotoFinishes() {
        let start = ContinuousClock.now
        var clock = PrintWait.Clock(start: start)
        func step(_ seconds: Int, done: Int) -> PrintWait.Step {
            let now = start.advanced(by: .seconds(seconds))
            return PrintWait.decide(elapsed: now - start, sinceProgress: clock.sinceProgress(done: done, now: now),
                                    done: done, total: 12, sheetShown: true, cancelled: false)
        }
        XCTAssertEqual(step(50, done: 0), .wait)
        XCTAssertEqual(step(100, done: 1), .wait, "a photo finished at 100 s: 100 s overall is fine")
        XCTAssertEqual(step(150, done: 2), .wait)
        XCTAssertEqual(step(209, done: 2), .wait, "59 s since the last photo")
        XCTAssertEqual(step(210, done: 2), .timedOut, "60 s since the last photo")
    }

    func testTexts() {
        XCTAssertEqual(PrintWait.title, "Getting photos ready")
        XCTAssertEqual(PrintWait.progress(done: 3, total: 12), "3 of 12 photos")
        XCTAssertEqual(PrintWait.progress(done: 0, total: 1), "0 of 1 photo")
        XCTAssertNil(PrintWait.notPrintedLine(0))
        XCTAssertEqual(PrintWait.notPrintedLine(1), "1 photo couldn't be printed.")
        let one = PrintWait.unreadable(["a.jpg"], total: 5)
        XCTAssertEqual(one.message, "“a.jpg” can't be read.")
        XCTAssertEqual(one.information, "It can't be printed.")
        let many = PrintWait.unreadable((1...12).map { "\($0).jpg" }, total: 30)
        XCTAssertEqual(many.message, "12 of 30 photos can't be read.")
        XCTAssertTrue(many.information.contains("“10.jpg” and 2 more. They can't be printed."), many.information)
        XCTAssertTrue(PrintWait.unreadable(["a.jpg"], total: 1).information.hasSuffix("Nothing is printed."))
        XCTAssertTrue(PrintWait.stopped(.noRoom, photos: 3).information.contains("free space"))
    }

    /// The loading sheet: the alert's empty informative text is not a VoiceOver stop; the count line stays.
    @MainActor
    func testEmptyTextsLeaveTheAccessibilityTree() throws {
        let alert = ShrikeAlert.make(message: PrintWait.title, style: .informational, buttons: [.cancel()])
        let line = NSTextField(labelWithString: "")
        let box = NSView(frame: NSRect(x: 0, y: 0, width: 260, height: 40))
        box.addSubview(line)
        alert.accessoryView = box
        alert.layout()
        let content = try XCTUnwrap(alert.window.contentView)
        PrintPrepSheet.hideEmptyTexts(in: content, keeping: line)
        func fields(_ view: NSView) -> [NSTextField] {
            view.subviews.flatMap { sub in ((sub as? NSTextField).map { [$0] } ?? []) + fields(sub) }
        }
        let empty = fields(content).filter { $0 !== line && $0.stringValue.isEmpty && !$0.isEditable }
        XCTAssertTrue(empty.allSatisfy(\.isHidden))
        XCTAssertFalse(line.isHidden, "the count line stays")
        XCTAssertTrue(fields(content).contains { $0.stringValue == PrintWait.title && !$0.isHidden })
    }
}

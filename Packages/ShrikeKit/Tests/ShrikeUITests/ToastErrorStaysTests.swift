//
//  ToastErrorStaysTests.swift
//  ShrikeUITests
//
//  An error that a newer toast covers before it could be read comes back
//  after it. The toast's clock is run by hand: no waiting.
//

import XCTest
import AppKit
@testable import ShrikeUI

@MainActor
final class ToastErrorStaysTests: XCTestCase {

    private func host() -> (ToastHostView, NSView) {
        let view = NSView(frame: NSRect(x: 0, y: 0, width: 900, height: 600)), host = ToastHostView(placement: .browser)
        host.install(in: view)
        return (host, view)
    }

    func testACoveredErrorComesBack() {
        let (host, view) = host()
        defer { _ = view }
        var ran = 0
        host.show(ToastContent("Couldn't undo.", kind: .error, actionTitle: "Kept Photos…")) { ran += 1 }
        host.show(.trashed("Moved “b.jpg” to the Trash."))
        XCTAssertEqual(host.content?.message, "Moved “b.jpg” to the Trash.", "what was just done is said at once")
        host.dismiss()
        XCTAssertEqual(host.content?.message, "Couldn't undo.")
        XCTAssertEqual(host.content?.kind, .error)
        host.performToastAction(nil)
        XCTAssertEqual(ran, 1, "with its button")
        XCTAssertNil(host.content, "once")
    }

    /// A progress card covers it as well; several errors come one after the other, each once.
    func testSeveralErrorsAndProgress() {
        let (host, view) = host()
        defer { _ = view }
        host.show(ToastContent("One.", kind: .error))
        host.show(ToastContent("Two.", kind: .error))
        var busy = ToastContent("Copying…")
        busy.progress = 0
        let ticket = host.showProgress(busy)
        host.dismissProgress(matching: ticket)
        XCTAssertEqual(host.content?.message, "One.")
        host.dismiss()
        XCTAssertEqual(host.content?.message, "Two.")
        host.show(ToastContent("Two.", kind: .error))     // said again: not twice
        host.dismiss()
        XCTAssertNil(host.content)
    }

    /// "Moved 2 items … Couldn't move …" with Undo: something else is undoable now, so its
    /// button goes. Its words do not.
    func testTheWordsStayWhenTheUndoButtonGoes() {
        for covered in [false, true] {
            let (host, view) = host(), mark = UndoTopMark(), manager = UndoManager()
            defer { _ = view }
            manager.groupsByEvent = false
            func step() { manager.beginUndoGrouping(); manager.registerUndo(withTarget: self) { _ in }; manager.endUndoGrouping() }
            step()
            var content = ToastContent.trashed("Moved 2 items to the Trash. Couldn't move “b.jpg”.")
            content.kind = .error
            host.showUndo(content, mark: mark, manager: manager)
            XCTAssertEqual(host.content?.actionTitle, "Undo")
            if covered {
                host.show(ToastContent("Saved."))
                host.dismiss()
            } else {
                mark.onChange?()
            }
            XCTAssertEqual(host.content?.message, content.message, "covered \(covered)")
            XCTAssertNil(host.content?.actionTitle)
            host.dismiss()
            XCTAssertNil(host.content)
        }
    }

    /// The window shows another folder: an old error is about nothing one sees. But where a photo is counts.
    func testAnotherFolder() {
        let (host, view) = host()
        defer { _ = view }
        host.show(ToastContent("Couldn't rotate.", kind: .error))
        let place = ToastContent("The old “a.jpg” is safe in Shrike's backups.", kind: .error)
        host.show(place)
        host.show(ToastContent("Couldn't put it back.", kind: .error, actionTitle: "Kept Photos…"))
        host.show(ToastContent("Saved."))
        host.showsAnotherFolder()
        XCTAssertEqual(host.content?.message, "Saved.")
        host.dismiss()
        XCTAssertEqual(host.content?.message, place.message)
        host.dismiss()
        XCTAssertEqual(host.content?.message, "Couldn't put it back.")
        host.dismiss()
        XCTAssertNil(host.content)
    }

    /// Read already, or closed: it does not come back.
    func testAnErrorThatHadItsTimeIsOver() {
        let (host, view) = host()
        defer { _ = view }
        host.show(ToastContent("One.", kind: .error))
        host.endClockForTesting()
        host.show(ToastContent("Saved."))
        host.dismiss()
        XCTAssertNil(host.content)
        host.show(ToastContent("Two.", kind: .error))
        host.dismiss()
        XCTAssertNil(host.content)
        // Not an error: nothing comes back.
        host.show(ToastContent("Three."))
        host.show(ToastContent("Four."))
        host.dismiss()
        XCTAssertNil(host.content)
    }
}

//
//  PumpFreeTestRunner.swift
//  ShrikeUITests
//
//  Runs an async test body without XCTest's waiter, for tests that
//  assert a closed window is freed.
//
//  Why: while an `async` XCTest method runs, XCTest waits for it in
//  `-[XCTWaiter _waitForExpectations:...]`, which pushes one autorelease
//  pool for the whole method. Every 0.1 s its
//  `+[XCTWaiter _synchronouslyWaitForTimeInterval:]` takes the pending
//  NSApp events (`nextEventMatchingMask:` + `sendEvent:`) outside any
//  run-loop callout, so they run in that method-long pool. `sendEvent:`
//  autoreleases the event's window (`-[NSApplication _findWindowUsingCache:]`,
//  `-[NSWindow _windowMoved:]`, ...), so a window that got a window-server
//  event stays alive until the test method returns, however long the test
//  waits for it to be freed.
//  XCTest only does this when NSApp already existed at the first wait of
//  the process: it looks once and keeps the answer
//  (`_XCNSApp.applicationObject`). Which answer it gets can differ from run
//  to run. On the GitHub runner it was the app (the leaks dumps of the
//  2026-10-22 release gate show it as a root and the closed viewers held only
//  by the main thread's autorelease pool), and on 2026-12-27 in one full run
//  on the Mac, too. Proved that day with the answer set by hand: every closed
//  viewer stayed until its async test method returned (one `windowMoved` from
//  the window server is enough), and was freed in 20 ms in the form below.
//  Who makes NSApp that early in some runs is not known.
//
//  Here the test method is synchronous: the body runs as a main-actor task
//  and this function turns the main run loop itself, one autorelease pool
//  per turn. CFRunLoop gives every callout (main-queue jobs, observers,
//  timers) its own pool, and no XCTest waiter is on the stack, so nothing
//  outlives the window except real references. NSApp events are left in
//  the queue, as they are on the Mac.
//

import AppKit
import XCTest

@MainActor
private final class PumpFreeOutcome {
    var result: Result<Void, any Error>?
}

extension XCTestCase {

    /// Runs `body` to its end without an XCTest waiter on the stack.
    /// Each turn of the run loop is followed by a poll: a turn whose limit is over
    /// before the loop goes to wait (a slow `beforeWaiting` observer, a busy Mac) ends
    /// without a look at the main queue, and the body, which goes on from there, would
    /// starve. A poll calls no such observer and takes what is in the queue.
    /// Call it from a synchronous test method; errors thrown by `body`
    /// are rethrown. Fails the test if `body` does not finish in
    /// `timeout` seconds.
    @MainActor
    func runWithoutXCTestEventPump(timeout: TimeInterval = 120,
                                   file: StaticString = #filePath, line: UInt = #line,
                                   _ body: @escaping @MainActor () async throws -> Void) throws {
        let outcome = PumpFreeOutcome()
        let task = Task { @MainActor in
            do { try await body(); outcome.result = .success(()) } catch { outcome.result = .failure(error) }
        }
        let deadline = Date().addingTimeInterval(timeout)
        while outcome.result == nil {
            if Date() > deadline {
                task.cancel()
                XCTFail("The test body did not finish in \(Int(timeout)) s", file: file, line: line)
                return
            }
            autoreleasepool { _ = RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.01)) }
            autoreleasepool { _ = CFRunLoopRunInMode(.defaultMode, 0, true) }
        }
        try outcome.result?.get()
    }
}

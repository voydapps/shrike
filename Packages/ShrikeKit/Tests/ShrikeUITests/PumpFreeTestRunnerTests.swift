//
//  PumpFreeTestRunnerTests.swift
//  ShrikeUITests
//
//  `runWithoutXCTestEventPump` exists so that no XCTest waiter (and so no
//  XCTest event pump with its method-long autorelease pool) is on the
//  stack while a window-lifetime test runs. An `async` test method fails
//  this check: every run-loop turn of its wait runs inside
//  `+[XCTWaiter _synchronouslyWaitForTimeInterval:]`.
//

import AppKit
import XCTest

@MainActor
final class PumpFreeTestRunnerTests: XCTestCase {

    @MainActor
    private final class Stacks {
        /// Return addresses: names are slow to look up, and the run loop is waiting.
        var turns: [[NSNumber]] = []

        /// For each turn, whether an XCTest waiter was on the stack. After the body.
        var underWaiter: [Bool] {
            turns.map { turn in
                turn.contains { address in
                    var info = Dl_info()
                    return dladdr(UnsafeRawPointer(bitPattern: address.uintValue), &info) != 0
                        && info.dli_sname.map { String(cString: $0).contains("XCTWaiter") } ?? false
                }
            }
        }
    }

    /// Lets the run loop go to sleep a few times and records, for each
    /// `beforeWaiting` callout, whether an XCTest waiter is on the stack.
    private static func observeRunLoopTurns(into stacks: Stacks) async {
        let observer = CFRunLoopObserverCreateWithHandler(nil, CFRunLoopActivity.beforeWaiting.rawValue, true, 0) { _, _ in
            MainActor.assumeIsolated { stacks.turns.append(Thread.callStackReturnAddresses) }
        }
        CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
        for _ in 0..<5 { try? await Task.sleep(nanoseconds: 20_000_000) }
        CFRunLoopRemoveObserver(CFRunLoopGetMain(), observer, .commonModes)
    }

    func testTheRunLoopTurnsWithoutAnXCTestWaiter() throws {
        let stacks = Stacks()
        try runWithoutXCTestEventPump { await Self.observeRunLoopTurns(into: stacks) }
        XCTAssertFalse(stacks.turns.isEmpty, "The run loop went to sleep while the body waited")
        XCTAssertFalse(stacks.underWaiter.contains(true),
                       "No run-loop turn of the body may run inside an XCTest waiter (its event pump keeps windows alive)")
    }

    /// The other case, so that the look at the stack above can see a waiter at all.
    func testAnAsyncTestMethodWaitsInsideAnXCTestWaiter() async {
        let stacks = Stacks()
        await Self.observeRunLoopTurns(into: stacks)
        XCTAssertTrue(stacks.underWaiter.contains(true))
    }

    /// An observer that takes longer than a turn may last (10 ms): the body still goes on.
    func testASlowObserverDoesNotStarveTheBody() throws {
        for milliseconds in [15.0, 40, 400] {
            var isAtEnd = false
            try runWithoutXCTestEventPump(timeout: 20) {
                let observer = CFRunLoopObserverCreateWithHandler(nil, CFRunLoopActivity.beforeWaiting.rawValue, true, 0) { _, _ in
                    let end = Date().addingTimeInterval(milliseconds / 1000)
                    while Date() < end {}       // on purpose: busy, as a slow look at the stack is
                }
                CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
                defer { CFRunLoopRemoveObserver(CFRunLoopGetMain(), observer, .commonModes) }
                for _ in 0..<5 { try await Task.sleep(nanoseconds: 20_000_000) }   // work that goes on from the main queue
                isAtEnd = true
            }
            XCTAssertTrue(isAtEnd, "\(milliseconds) ms")
        }
    }

    func testTheBodyRunsToItsEndAndItsErrorIsRethrown() {
        struct Marker: Error {}
        var reachedEnd = false
        XCTAssertNoThrow(try runWithoutXCTestEventPump {
            try? await Task.sleep(nanoseconds: 10_000_000)   // simulated async work in the body; the runner waits for the body, not for a clock
            reachedEnd = true
        })
        XCTAssertTrue(reachedEnd)
        XCTAssertThrowsError(try runWithoutXCTestEventPump { throw Marker() }) { XCTAssertTrue($0 is Marker) }
    }
}

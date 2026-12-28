import AppKit
import XCTest
@testable import ShrikeRendering

@MainActor
final class AnimationClockTests: XCTestCase {
    func testClockStopsAndReleasesCallbackOnInvalidate() async throws {
        final class Token {}
        var token: Token? = Token(); weak let weakToken = token
        var ticks = 0
        let clock = ActiveAnimationClock { [held = token] _ in
            withExtendedLifetime(held) {}; ticks += 1; return true
        }
        token = nil
        await TestWait.until(every: .milliseconds(5)) { ticks > 0 }
        XCTAssertGreaterThan(ticks, 0)
        clock.invalidate(); XCTAssertNil(weakToken)
        let stopped = ticks
        try await Task.sleep(for: .milliseconds(25))
        XCTAssertEqual(ticks, stopped)
    }
}

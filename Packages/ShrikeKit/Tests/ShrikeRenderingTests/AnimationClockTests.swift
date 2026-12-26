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
        for _ in 0..<100 { if ticks > 0 { break }; try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertGreaterThan(ticks, 0)
        clock.invalidate(); XCTAssertNil(weakToken)
        let stopped = ticks
        try await Task.sleep(for: .milliseconds(25))
        XCTAssertEqual(ticks, stopped)
    }
}

//
//  TestWait.swift
//  Copied into every test target (the targets share no code), like TestPerf.swift.
//
//  How long a test waits for something that must happen. Such a wait ends as
//  soon as it has happened, so the limit costs nothing in a green run; it only
//  ends a run in which it never comes. It is long because a busy machine can
//  take ten times as long for one step, and well below the 120 s of silence
//  after which Scripts/swift-test-guarded.py takes a run for hung.
//
//  Not for a wait that must run out (that nothing happens): that one always
//  takes its whole time, so it has a short time of its own at the call.
//

import Foundation

enum TestWait {
    /// In seconds.
    static let limit: TimeInterval = 30
    static let duration: Duration = .seconds(30)
    /// The end of a wait that begins now.
    static var end: Date { Date().addingTimeInterval(limit) }

    /// Looks every `pause` until `isDone`, or until the limit is over; the
    /// assertion that follows says what is missing then.
    static func until(every pause: Duration = .milliseconds(10), isolation: isolated (any Actor)? = #isolation,
                      _ isDone: () async throws -> Bool) async rethrows {
        let end = self.end
        while try await !isDone(), Date() < end { try? await Task.sleep(for: pause) }
    }
}

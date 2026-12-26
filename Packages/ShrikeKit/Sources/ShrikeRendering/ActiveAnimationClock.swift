import AppKit
import QuartzCore

/// A 120 Hz timer for one view animation: calls back on the main thread
/// until the callback returns false or `invalidate()` is called.
@MainActor
public final class ActiveAnimationClock {
    private var timer: Timer?
    private var callback: ((CFTimeInterval) -> Bool)?

    public init(callback: @escaping @MainActor (CFTimeInterval) -> Bool) {
        self.callback = callback
        let timer = Timer(timeInterval: 1.0 / 120, repeats: true) { [weak self] timer in
            guard self != nil else { timer.invalidate(); return }
            MainActor.assumeIsolated { self?.tick() }
        }
        self.timer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    private func tick() {
        if callback?(CACurrentMediaTime()) != true { invalidate() }
    }

    public func invalidate() {
        timer?.invalidate(); timer = nil
        callback = nil
    }
}

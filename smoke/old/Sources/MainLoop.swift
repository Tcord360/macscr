import Foundation

/// Runs work on the main thread straight from its run loop.
///
/// While an alert opened from a `Task` or a dispatch block is on screen, the main queue is
/// blocked: nothing sent there (`DispatchQueue.main`, `Task { @MainActor … }`) runs until the
/// alert closes. The run loop keeps going, so the overlay uses that and works over alerts too.
enum MainLoop {
    /// Something scheduled, which can still be called off.
    struct Job {
        fileprivate let timer: CFRunLoopTimer
        func cancel() { CFRunLoopTimerInvalidate(timer) }
    }

    /// Call from any thread.
    @discardableResult
    static func run(after delay: TimeInterval = 0, _ work: @escaping @MainActor () -> Void) -> Job {
        let timer: CFRunLoopTimer = CFRunLoopTimerCreateWithHandler(
            nil, CFAbsoluteTimeGetCurrent() + delay, 0, 0, 0
        ) { _ in
            MainActor.assumeIsolated { work() }
        }
        CFRunLoopAddTimer(CFRunLoopGetMain(), timer, .commonModes)
        CFRunLoopWakeUp(CFRunLoopGetMain())
        return Job(timer: timer)
    }
}

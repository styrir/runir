import Darwin
import Foundation

/// What can wait for a disk, a lock or another process never runs on the main thread, which only draws and takes
/// input. Most such work is too short to measure on a healthy disk, so the functions that do it call `expect()`, and
/// whoever listens, a test run and the tests, hears of each time one is called on the main thread after all. In the
/// app that is given to its owner nobody can listen, and nothing happens: see `HOLD_CHECK` in `Package.swift`.
package enum OffMain {
    #if HOLD_CHECK
    private static let lock = NSLock()
    nonisolated(unsafe) private static var listener: (@Sendable (String) -> Void)?

    package static func listen(_ listener: (@Sendable (String) -> Void)?) { lock.withLock { self.listener = listener } }

    package static func expect(_ what: String = #function) {
        guard pthread_main_np() != 0 else { return }
        lock.withLock { listener }?(what)
    }
    #else
    @inlinable package static func expect() {}
    #endif
}

import Foundation

/// Every call on a store can wait: for another process, for the disk, for a lock. None belongs on the main thread of an
/// app. Debug builds can be told to refuse such calls at once for a store, so that a test finds them without having to
/// hit the moment when one blocks. Tests themselves use stores on the main thread, so it is asked for one directory.
package enum MainThreadRule {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var directories: Set<String> = []
    nonisolated(unsafe) private static var refused: [String] = []

    package static func refuse(for directory: URL) { lock.withLock { _ = directories.insert(key(directory)) } }
    /// The calls that were refused.
    package static var violations: [String] { lock.withLock { refused } }

    @inline(__always) static func check(_ directory: URL, _ call: StaticString = #function) throws {
        #if DEBUG
        guard Thread.isMainThread else { return }
        let isRefused = lock.withLock {
            guard !directories.isEmpty, directories.contains(key(directory)) else { return false }
            refused.append("\(call)")
            return true
        }
        if isRefused { throw MinniError.invalid("\(call) was called on the main thread") }
        #endif
    }

    // Small looks at files that cannot throw say so to whoever listens, as `OffMain` does in RunirSources, which this
    // package's core does not know. Nobody can listen in an app that is given to its owner.
    #if HOLD_CHECK
    nonisolated(unsafe) private static var listener: (@Sendable (String) -> Void)?

    package static func listen(_ listener: (@Sendable (String) -> Void)?) { lock.withLock { self.listener = listener } }

    static func expect(_ call: String = #function) {
        guard Thread.isMainThread else { return }
        lock.withLock { listener }?(call)
    }
    #else
    @inline(__always) static func expect() {}
    #endif

    private static func key(_ directory: URL) -> String { directory.resolvingSymlinksInPath().standardizedFileURL.path }
}

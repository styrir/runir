import Foundation
import MinniCore

/// Lets work be stopped from another thread, between steps. Used by the Recollection search.
final class CancelFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var flag = false
    var isCancelled: Bool { lock.withLock { flag } }
    func cancel() { lock.withLock { flag = true } }
}

/// What is stored, read through the core library's read-only open, so Forget can show how much a
/// request matches before confirmation. The core counts by app and by site with one
/// query that reads no text, using the same matching as its Forget: an app by bundle identifier (or
/// exact app name), a site by host and subdomains, only activity the agent captured itself.
protocol StoredActivityReading: Sendable {
    /// Exactly how many items the request matches.
    func count(_ request: ForgetRequest) throws -> Int
    /// The sites with stored activity, newest first.
    func sites() throws -> [String]
}

enum StoredActivityError: Error, Equatable {
    /// No store file yet: nothing is stored.
    case noStore
    case unreadable
}

struct StoredActivityReader: StoredActivityReading {
    let directory: URL

    func count(_ request: ForgetRequest) throws -> Int {
        try reading { store in
            switch request.target {
            case .everything: try store.capturedCount(start: request.start, end: request.end)
            case .app(let value): try store.capturedCount(app: value, start: request.start, end: request.end)
            case .site(let domain): try store.capturedCount(site: domain, start: request.start, end: request.end)
            }
        }
    }

    func sites() throws -> [String] {
        try reading { store in try store.capturedSites().map(\.host) }
    }

    private func reading<T>(_ work: (EventStore) throws -> T) throws -> T {
        do { return try EventStore.reading(directory: directory, work) }
        catch CaptureReadError.storeMissing { throw StoredActivityError.noStore }
    }
}

import Foundation

/// A filesystem call may outlive cancellation. Only detached workers touch
/// the input. A timed-out worker cannot save anything, and a later pass skips
/// its source until the outstanding read has actually returned.
package struct SessionReadLimit: Sendable {
    private let running = DispatchGroup()
    package let duration: Duration
    package let sleepUntil: @Sendable (ContinuousClock.Instant) async throws -> Void

    package init(_ duration: Duration, sleepUntil: @escaping @Sendable (ContinuousClock.Instant) async throws -> Void = {
        try await Task.sleep(until: $0, clock: .continuous)
    }) {
        self.duration = duration
        self.sleepUntil = sleepUntil
    }

    var busy: Bool { running.wait(timeout: .now()) == .timedOut }

    func call<T: Sendable>(priority: TaskPriority = .userInitiated, _ work: @escaping @Sendable () throws -> T) async throws -> T {
        try Task.checkCancellation()
        let (stream, send) = AsyncStream.makeStream(of: Result<T, Error>.self)
        running.enter()
        let worker = Task.detached(priority: priority) {
            let result = Result { try autoreleasepool(invoking: work) }
            running.leave()
            send.yield(result)
        }
        let timer = Task {
            try await sleepUntil(.now + duration)
            send.finish()
        }
        defer { worker.cancel(); timer.cancel(); send.finish() }
        for await answer in stream { return try answer.get() }
        try Task.checkCancellation()
        throw SourceRefusal(reason: "Reading stalled. Skipped this update.", reach: .source)
    }
}

import AppKit
import MinniCore
import Testing
import TestSupport
@testable import RunirCompanion
@testable import RunirSources

/// What opening a list and quitting come down to, tried without a window.
@Suite(.limited) @MainActor
struct NoWindowTests {
    /// Time goes on only by sleeping, and each sleep takes as long as it is told to.
    private final class Late: _Concurrency.Clock, @unchecked Sendable {
        struct Instant: InstantProtocol {
            typealias Duration = Swift.Duration
            var offset = Swift.Duration.zero
            func advanced(by duration: Duration) -> Instant { Instant(offset: offset + duration) }
            func duration(to other: Instant) -> Duration { other.offset - offset }
            static func < (a: Instant, b: Instant) -> Bool { a.offset < b.offset }
        }
        var now = Instant()
        let minimumResolution = Swift.Duration.zero
        private let takes: Swift.Duration
        init(_ takes: Swift.Duration) { self.takes = takes }
        func sleep(until deadline: Instant, tolerance: Swift.Duration?) async throws { now = now.advanced(by: takes) }
    }

    private func steps(_ all: Int, eachTaking duration: Duration) async -> [Int] {
        var shown: [Int] = []
        await RowSteps.grow(from: 0, to: all, clock: Late(duration)) { shown.append($0) }
        return shown
    }

    @Test func aListComesInStepsAndNotInManyOnceTheyAreLate() async {
        let small = Array(stride(from: 6, through: 72, by: 6))
        #expect(await steps(500, eachTaking: .milliseconds(40)) == small + [.max])
        #expect(await steps(10, eachTaking: .milliseconds(40)) == [6, .max])
        // The main thread was kept from it for four seconds at a time, and it took 13 of those.
        #expect(await steps(500, eachTaking: .seconds(4)) == [.max])
        #expect(await steps(500, eachTaking: .milliseconds(400)) == [6, 12, .max])
    }

    /// Quitting while a Forget waits for its turn says what becomes of it, and the owner can stay.
    @Test func quittingDuringAForgetSaysWhatBecomesOfIt() async throws {
        await #expect(processExitsWith: .success) { @MainActor in
            NSApplication.shared.setActivationPolicy(.prohibited)
            let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            let store = try await offMain { try ActivityStore(directory: folder) }
            let turns = WindowTurn(window: try await offMain { try StoreWindow(directory: folder) }, adapters: [])
            await turns.settle()
            let ingest = IngestCoordinator(store: store, adapters: [], turns: turns)
            let capture = CaptureModel(settings: CaptureSettings(directory: folder.appendingPathComponent("none"), unsavedStore: MemoryUnsavedStore()))
            capture.coordinator = ingest
            let delegate = AppDelegate()
            (delegate.capture, delegate.turns) = (capture, turns)
            let gate = try StoreLock(.writer, in: URL(fileURLWithPath: String(cString: realpath(folder.path, nil)!)).path)
            try gate.acquire(blocking: false)
            let forget = Task { _ = try await ingest.forget(.source("alpha")) }
            while turns.forget == nil { try await Task.sleep(for: .milliseconds(5)) }
            let question = try #require(turns.quitQuestion)
            nonisolated(unsafe) var said: [String] = [], answer = NSApplication.ModalResponse.alertFirstButtonReturn
            delegate.ask = { said.append($0.messageText + $0.informativeText); return answer }
            RunLoop.main.perform {
                MainActor.assumeIsolated {
                    let stays = delegate.applicationShouldTerminate(NSApp) == .terminateCancel
                    answer = .alertSecondButtonReturn
                    let goes = delegate.applicationShouldTerminate(NSApp) == .terminateLater
                    let isRight = stays && goes && said == [question.title + question.text, question.title + question.text] && !forget.isCancelled
                    try? FileManager.default.removeItem(at: folder)
                    exit(isRight ? 0 : 1)
                }
            }
            try await Task.sleep(for: .seconds(60))
        }
    }

    /// A utility of the owner's asked the app to quit three seconds after its window had closed. A Forget was still
    /// running, so the app asked whether to, with nobody there. Once the Forget is over there is nothing left to ask.
    @Test func aQuestionGoesWithItsReasonAndTheQuitGoesOn() async throws {
        await #expect(processExitsWith: .success) { @MainActor in
            NSApplication.shared.setActivationPolicy(.prohibited)
            let folder = try makeLargeStore(count: 50, appEvents: 50)
            let gate = DispatchSemaphore(value: 0)
            let settings = CaptureSettings(directory: folder, openStore: { gate.wait(); return try EventStore(directory: $0) },
                                           unsavedStore: MemoryUnsavedStore())
            let model = CaptureModel(settings: settings)
            await model.prepare()
            let delegate = AppDelegate()
            delegate.capture = model
            nonisolated(unsafe) var isAnswered = false, wasAnsweredInTime = false
            delegate.stopAsking = { isAnswered = true }
            delegate.ask = { _ in
                gate.signal()
                let limit = Date().addingTimeInterval(20)
                while !isAnswered, Date() < limit { RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.05)) }
                wasAnsweredInTime = isAnswered
                return isAnswered ? .abort : .alertFirstButtonReturn
            }
            model.forget(ForgetRequest(target: .app("dev.example.target"), start: 0, end: .max), sentence: "")
            try #require(model.isForgetting)
            // From the run loop, as AppKit asks: within a task the main queue would not be served meanwhile.
            RunLoop.main.perform {
                MainActor.assumeIsolated {
                    let reply = delegate.applicationShouldTerminate(NSApp)
                    try? FileManager.default.removeItem(at: folder)
                    exit(wasAnsweredInTime && reply == .terminateLater && !model.isForgetting ? 0 : 1)
                }
            }
            try await Task.sleep(for: .seconds(60))
        }
    }
}

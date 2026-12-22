import Foundation
import Testing
import TestSupport
@testable import RunirCompanion
@testable import RunirSources

/// No answer that was asked for before the hiding is shown after it. The name is what `--filter ForgetFinish` finds.
@Suite(.limited) @MainActor struct ForgetFinishLateAnswersTests {
    private let store: ActivityStore
    private let answers = LateAnswers()

    init() throws {
        let folder = removedAfterTest(FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        store = try ActivityStore(directory: folder)
        try store.ingest([
            ActivityRecord(source: "alpha", sourceReference: "old", kind: .ownerTurn, startMs: 1_000, text: "dandelion forgotten"),
            ActivityRecord(source: "beta", sourceReference: "kept", kind: .ownerTurn, startMs: 1_000, text: "dandelion kept")
        ])
    }

    /// Has the answer in hand, and is held up before it can give it.
    private func suspended(_ gate: IngestGate) -> @Sendable @concurrent () async throws -> [String] {
        { [store] in
            try await offMain {
                let found = try store.search("dandelion").map(\.text).sorted()
                gate.pause()
                return found
            }
        }
    }

    @Test func aQuerySuspendedBeforeTheHidingDeliversNothingAfterIt() async throws {
        let gate = IngestGate()
        var shown: [[String]] = []
        let late = Task { try await answers.ask(suspended(gate)) { shown.append($0) } }
        await gate.wait()
        answers.hide()
        #expect(answers.isHidden)
        _ = try await offMain { [store] in try store.forget(.source("alpha")) }
        // Also when everything is shown again before it comes back.
        answers.show()
        gate.release.signal()
        await #expect(throws: CancellationError.self) { try await late.value }
        #expect(shown.isEmpty)

        // What is asked afterwards is answered, with what was kept and nothing else.
        try await answers.ask({ [store] in try store.search("dandelion").map(\.text) }) { shown.append($0) }
        #expect(shown == [["dandelion kept"]])
    }

    @Test func aQueryIsAnsweredIfNothingIsHiddenMeanwhile() async throws {
        let gate = IngestGate()
        var shown: [[String]] = []
        let asked = Task { try await answers.ask(suspended(gate)) { shown.append($0) } }
        await gate.wait()
        gate.release.signal()
        try await asked.value
        #expect(shown == [["dandelion forgotten", "dandelion kept"]])
    }

    @Test func nothingIsAskedWhileHiddenUntilEveryHidingIsOver() async throws {
        let calls = LockedCounter()
        func ask() async throws { try await answers.ask({ calls.increment() }) { } }
        // A second Forget is confirmed while the first is still running.
        answers.hide()
        answers.hide()
        await #expect(throws: CancellationError.self) { try await ask() }
        answers.show()
        #expect(answers.isHidden)
        await #expect(throws: CancellationError.self) { try await ask() }
        #expect(calls.value == 0)
        answers.show()
        try await ask()
        #expect(calls.value == 1)
    }

    /// A long search need not go on, and what it says about having been stopped is nobody's business.
    @Test(arguments: [false, true]) func hidingOrTheAskerStopsTheQuery(isAsker: Bool) async throws {
        struct Interrupted: Error {}
        let begun = AsyncStream.makeStream(of: Void.self), stopped = LockedCounter()
        let asked = Task {
            try await answers.ask({
                begun.continuation.yield()
                // Cut short by the cancellation; otherwise it ends by itself and was not stopped.
                try? await Task.sleep(for: .seconds(30))
                if Task.isCancelled { stopped.increment() }
                throw Interrupted()
            }) { Issue.record("an answer was delivered") }
        }
        for await _ in begun.stream { break }
        if isAsker { asked.cancel() } else { answers.hide() }
        await #expect(throws: CancellationError.self) { try await asked.value }
        #expect(stopped.value == 1)
    }

    @Test func aQueryThatFailsSaysSo() async {
        await #expect(throws: ActivityStoreError.storeBusy) {
            try await answers.ask({ throw ActivityStoreError.storeBusy }) { }
        }
    }
}

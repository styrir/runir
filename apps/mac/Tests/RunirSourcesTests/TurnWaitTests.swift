import Darwin
import Foundation
import Testing
import TestSupport
@testable import RunirSources

/// How long a turn waits for writers that do not stand aside for its mark.
@Suite(.limited, .serialized) struct TurnWaitTests {
    let sandbox: Sandbox
    init() throws { sandbox = try Sandbox() }

    /// Takes one step after another with nothing between them, and adds a byte to `steps` as each begins.
    private static func write(_ folder: URL, until isOver: () -> Bool) throws {
        let store = try ActivityStore(directory: folder)
        let log = open(folder.deletingLastPathComponent().appendingPathComponent("steps").path, O_WRONLY | O_CREAT | O_APPEND | O_CLOEXEC, 0o600)
        defer { close(log) }
        while !isOver() {
            try store.locked {
                guard Darwin.write(log, "x", 1) == 1 else { throw CocoaError(.fileWriteUnknown) }
                usleep(20_000)
            }
        }
    }

    private static func runWriter(_ folder: URL) async {
        setenv("RUNIR_WAIT_FOLDER", folder.path, 1)
        defer { unsetenv("RUNIR_WAIT_FOLDER") }
        await #expect(processExitsWith: .success) {
            let folder = URL(fileURLWithPath: ProcessInfo.processInfo.environment["RUNIR_WAIT_FOLDER"]!)
            let peer = try Peer(folder, child: true), tests = getppid()
            try peer.send()
            try TurnWaitTests.write(folder) { peer.ready() || getppid() != tests }
        }
    }

    @Test(arguments: [false, true]) func aTurnWaitsForOneStepOfAnyWriter(inAnotherProcess: Bool) async throws {
        let folder = sandbox.storeFolder, window = try StoreWindow(directory: folder), log = sandbox.path("steps")
        _ = try sandbox.store()
        let peer = try Peer(folder), stop = DispatchSemaphore(value: 0), ended = DispatchSemaphore(value: 0)
        async let child: Void = inAnotherProcess ? Self.runWriter(folder) : ()
        if inAnotherProcess { try peer.receive() } else {
            Thread.detachNewThread {
                do { try Self.write(folder) { stop.wait(timeout: .now()) == .success } } catch { Issue.record(error) }
                ended.signal()
            }
        }
        @Sendable func steps() -> Int { (try? FileManager.default.attributesOfItem(atPath: log)[.size] as? Int) ?? 0 }
        var begun: [Int] = []
        for _ in 0..<5 {
            let before = steps()
            while steps() < before + 2 { usleep(1000) }
            let turn = Task {
                let seen = Mutex(0), asked = Mutex(0)
                // From the turn's hold on the mark, not from `.wait`: it is before its first try, which a writer holding
                // the mark at that instant makes it repeat, much later on a busy Mac. The pause stands for that: the
                // writer steps on meanwhile, and none of it counts. To the turn's hold on the gate, with the mark still
                // in its hand: after it lets go, a writer of this process may run on, and that is not counted either.
                return try await StoreWindow.$onStep.withValue({
                    if $0 == .wait { usleep(100_000) } else if $0 == .next { asked.value = steps() } else if $0 == .held { seen.value = steps() }
                }) {
                    try await window.turn(.turn, confirmedMs: 1) { _ in seen.value - asked.value }
                }
            }
            let limit = Task { try await Task.sleep(for: .seconds(4)); turn.cancel() }
            begun.append((try? await turn.value) ?? -1)
            limit.cancel()
        }
        if inAnotherProcess { try peer.send() } else {
            stop.signal()
            #expect(await WriterGateTests.arrives(ended))
        }
        await child
        // With the mark in the turn's hand no writer can begin a step. One that it had passed the mark for may still begin.
        // (Once the mark is let go, a writer of the same process can run beside the turn's work. The review found that
        // harmless in the app: the window's lasting store is read-only and it runs one turn at a time.)
        #expect(begun.allSatisfy { (0...1).contains($0) }, "steps begun while the turn waited, -1 for more than 4 s: \(begun)")
    }

    /// The thread that opens the store for a turn is left behind when the owner cancels.
    @Test func aCancelledTurnCreatesNoStore() async throws {
        let folder = sandbox.storeFolder, window = try StoreWindow(directory: folder)
        let same = try StoreFolder(directory: folder, supported: StoreSchema.migrations.count)
        same.opening.release()
        nonisolated(unsafe) let gate = same.writer
        let held = DispatchSemaphore(value: 0), letGo = DispatchSemaphore(value: 0)
        Thread.detachNewThread {
            do { try gate.locked { held.signal(); letGo.wait() } } catch { Issue.record(error) }
        }
        #expect(await WriterGateTests.arrives(held))
        let turn = Task { try await window.turn(.turn, confirmedMs: 1) { _ in Issue.record("the work ran") } }
        // The opening has begun and stands at the gate. Any earlier it would see the cancellation before that.
        while !gate.isAwaited { try await Task.sleep(for: .milliseconds(1)) }
        turn.cancel()
        await #expect(throws: CancellationError.self) { try await turn.value }
        #expect(gate.isAwaited, "nothing was left behind, so this shows nothing")
        letGo.signal()
        // It has the folder's lock until it is over.
        while try WriterGateTests.held(folder.path) { try await Task.sleep(for: .milliseconds(1)) }
        #expect(access(sandbox.path("store/activity.sqlite"), F_OK) != 0)
    }

    private final class Mutex: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: Int
        init(_ value: Int) { stored = value }
        var value: Int { get { lock.withLock { stored } } set { lock.withLock { stored = newValue } } }
    }
}

import Foundation
import MinniCore
import RunirTestRun
import Testing
import TestSupport
@testable import RunirCompanion
@testable import RunirSources

/// The main thread opens no file and takes no lock that a save can hold: not at launch, not when a screen asks how a
/// Forget stands, not while a change is saved and not during a Forget. Tried in a process of its own, where nothing
/// but this uses the main thread.
@Suite(.limited)
struct OffMainTests {
    private static let folder = "RUNIR_TEST_OFF_MAIN"
    private final class Here {}

    @Test func launchingReadingChangingAndForgettingLeaveFilesAndLocksAlone() async throws {
        let base = removedAfterTest(FileManager.default.temporaryDirectory.appendingPathComponent("off-main-\(UUID().uuidString)", isDirectory: true))
        let made = try TestRunFolder.create(path: base.path)
        var plan = TestRunFiller.Plan()
        (plan.events, plan.sessionRecords, plan.days) = (300, 90, 10)
        try TestRunFiller.fill(made, plan: plan)
        setenv(Self.folder, made.root.path, 1)
        defer { unsetenv(Self.folder) }
        let result = await #expect(processExitsWith: .success, observing: [\.standardErrorContent]) { try await OffMainTests.launchReadChangeAndForget() }
        if let said = result?.standardErrorContent, !said.isEmpty { Issue.record("\(String(decoding: said, as: UTF8.self))") }
    }

    /// The capture agent's notice of a Forget is read by functions of its own package.
    @Test func theNoticeOfAForgetReadOnTheMainThreadIsHeardOf() async {
        await #expect(processExitsWith: .success) {
            await MainActor.run {
                nonisolated(unsafe) var heard = 0
                Launch.listenForFileUse { _ in heard += 1 }
                let nowhere = URL(fileURLWithPath: "/nowhere")
                _ = (EventStore.finishingForget(in: nowhere), EventStore.clearingForget(in: nowhere),
                     EventStore.unreadableForget(in: nowhere), EventStore.forgetDidNotStart(in: nowhere))
                #expect(heard == 4)
            }
        }
    }

    @MainActor private static func launchReadChangeAndForget() async throws {
        let made = try TestRunFolder.open(path: ProcessInfo.processInfo.environment[folder]!)
        Launch.listenForFileUse { what in
            let from = Thread.callStackSymbols.filter { $0.contains("RunirCompanion") }.prefix(6).joined(separator: "\n")
            FileHandle.standardError.write(Data("on the main thread: \(what)\n\(from)\n".utf8))
        }
        try #require(pthread_main_np() != 0)
        let capture = Launch.captureModel(.testRun(made))
        let reader = Bundle(for: Here.self).bundleURL.deletingLastPathComponent().appendingPathComponent("runir-reader-testrun")
        let reads = WindowReads(directory: made.activity, program: .init(file: reader, arguments: ["--window", "--test-run", made.root.path]))
        let turns = try await Launch.window(.testRun(made), capture: capture)
        let ingest = try await Launch.coordinator(.testRun(made), capture: capture, turns: turns, reads: reads)
        capture.coordinator = ingest
        func ask() { _ = (ingest.status(agent: ""), ingest.finishingCapture, ingest.pendingErasure, capture.snapshot, capture.forgetApps, capture.isViewOnly) }
        ask()
        ingest.start()
        // The window reads the capture folder meanwhile.
        while reads.health != .upToDate || ingest.progress != nil { try await Task.sleep(for: .milliseconds(20)); ask() }
        guard try await offMain({ [store = ingest.store] in try store.recordedSources() }).contains("capture") else { fatalError("nothing captured") }
        await capture.reload()
        capture.choose(.deny, bundleID: "dev.example.calendar", name: "Calendar")
        capture.newSite = "example.org"
        capture.addSite()
        ask()
        await capture.settleSaved()
        #expect(capture.changes.isEmpty)
        capture.forget(ForgetRequest(target: .app("dev.example.notes"), start: 0, end: Clock.milliseconds()), sentence: "")
        while capture.isForgetting { try await Task.sleep(for: .milliseconds(20)); ask() }
        guard case .finished = capture.forgetStatus else { fatalError("\(capture.forgetStatus)") }
        _ = await QuitPolicy.stopForQuit(ingest: ingest, capture: capture, settle: true)
    }
}

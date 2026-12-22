import Darwin
import Foundation
import Testing
import TestSupport
import RunirTestRun
@testable import RunirCompanion
@testable import RunirSources

/// Quitting closes the store properly, also when asked to by a signal, and never takes longer than the deadline.
@Suite(.limited) @MainActor
struct QuitTests {
    /// SIGTERM goes through a handler instead of ending the process. A signal a test can send without ending
    /// the test run stands in for it; the real ones are the defaults.
    @Test func aTerminationSignalRunsTheHandlerInsteadOfEndingTheProcess() async throws {
        #expect(QuitSignals.defaultSignals == [SIGTERM, SIGINT])
        let received = LockedCounter()
        let watcher = QuitSignals(signals: [SIGUSR2]) { number in
            #expect(number == SIGUSR2)
            received.increment()
        }
        kill(getpid(), SIGUSR2)
        let deadline = Date().addingTimeInterval(60)
        while received.value == 0, Date() < deadline { try await Task.sleep(for: .milliseconds(20)) }
        #expect(received.value == 1)
        withExtendedLifetime(watcher) {}
    }

    private final class Locator {}

    #if DEBUG
    nonisolated static let exits = ["signal", "menu", "close", "forget", "called off", "told", "question", "outlived"]
    #else
    nonisolated static let exits = ["signal"]
    #endif

    /// "called off": a signal arrives while Quit in the menu closes the store, and that quit is then called off because
    /// a change could not be saved. "told": it arrives once the owner has been told so. "question": it arrives while the owner is asked whether to quit during a Forget.
    /// "outlived": nobody answers that question, and the Forget it is about comes to its end.
    @Test(.serialized, arguments: exits)
    @concurrent nonisolated func theAppMergesItsLogAndExits(_ action: String) async throws {
        #expect(pthread_main_np() == 0)
        let root = removedAfterTest(FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        let run = try TestRunFolder.create(path: root.path)
        var plan = TestRunFiller.Plan()
        plan.events = 300
        plan.days = 7
        plan.sessionRecords = 90
        try TestRunFiller.fill(run, plan: plan)
        let settings = CaptureSettings(directory: run.capture)
        let request = ForgetRequest(target: .app("dev.example.sketchpad"), start: 0, end: .max)
        if action == "forget" { try #require((settings.matchCount(request) ?? 0) > 0) }

        let child = childProcess(), input = Pipe()
        child.executableURL = Bundle(for: Locator.self).bundleURL.deletingLastPathComponent().appendingPathComponent("RunirCompanion")
        child.arguments = ["--test-run", root.path]
        child.standardInput = input
        if action != "signal" { child.environment?["RUNIR_TEST_QUIT"] = action }
        try child.run()
        defer {
            // Not for one that has ended by itself: away from the main thread that call then sometimes never returns.
            if child.isRunning {
                kill(child.processIdentifier, SIGKILL)
                while child.isRunning { usleep(10_000) }
            }
        }
        let log = run.activity.appendingPathComponent("activity.sqlite-wal")
        func bytes() throws -> Int64 {
            var info = stat()
            if lstat(log.path, &info) == 0 { return info.st_size }
            if errno == ENOENT { return 0 }
            throw CocoaError(.fileReadUnknown)
        }
        let ready = ContinuousClock.now + .seconds(45)
        while child.isRunning, try bytes() <= 32, .now < ready { try await Task.sleep(for: .milliseconds(10)) }
        try #require(child.isRunning && (try bytes()) > 32)
        if action == "called off" || action == "told" {
            // The settings cannot be written through a link.
            let config = run.capture.appendingPathComponent("config.json"), moved = run.capture.appendingPathComponent("moved.json")
            try FileManager.default.moveItem(at: config, to: moved)
            try FileManager.default.createSymbolicLink(at: config, withDestinationURL: moved)
        }
        let start = ContinuousClock.now
        if action == "signal" {
            try #require(kill(child.processIdentifier, SIGTERM) == 0)
        } else {
            try input.fileHandleForWriting.write(contentsOf: Data([1]))
        }
        let limit: Duration = action == "signal" ? .seconds(5) : .seconds(10)
        while child.isRunning, .now - start < limit { try await Task.sleep(for: .milliseconds(10)) }
        try #require(!child.isRunning, "The app did not exit after \(action)")
        print("Quit by \(action) in \(ContinuousClock.now - start)")
        #expect(child.terminationReason == .exit && child.terminationStatus == 0)
        #expect(try bytes() == 0)
        if action == "forget" { #expect(settings.matchCount(request) == 0) }
    }
}

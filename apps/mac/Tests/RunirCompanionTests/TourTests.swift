import Foundation
import Testing
import TestSupport
@testable import RunirCompanion
@testable import RunirTestRun

/// The tour of `scripts/check-interface-holds.sh` in the real app, in a process of its own.
@Suite(.limited)
struct TourTests {
    private final class Locator {}

    /// A click that is lost leaves the page as high as a click on another thickness does. The tour has to notice all the
    /// same, without Accessibility, and everything else on the Timeline has to have been pressed.
    @Test func aDroppedClickIsNotCoveredThoughThePageIsAsHigh() async throws {
        let run = try TestRunFolder.create(path: removedAfterTest(FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)).path)
        var plan = TestRunFiller.Plan()
        (plan.events, plan.sessionRecords, plan.days) = (300, 900, 7)
        try TestRunFiller.fill(run, plan: plan)
        let request = TourRequest(during: .rest, reader: false, ending: .signal, endingOnly: false, only: "timeline", drop: "Your minutes")
        try JSONEncoder().encode(request).write(to: run.root.appendingPathComponent("tour.json"))

        let child = childProcess()
        child.executableURL = Bundle(for: Locator.self).bundleURL.deletingLastPathComponent().appendingPathComponent("RunirCompanion")
        child.arguments = ["--test-run", run.root.path]
        try child.run()
        defer {
            kill(child.processIdentifier, SIGKILL)
            while child.isRunning { usleep(10_000) }
        }
        let log = run.root.appendingPathComponent("tour.log")
        func lines() -> [String] { ((try? String(contentsOf: log, encoding: .utf8)) ?? "").split(separator: "\n").map(String.init) }
        let limit = ContinuousClock.now + .seconds(220)
        while child.isRunning, lines().last != "done", .now < limit { try await Task.sleep(for: .milliseconds(200)) }

        let said = lines()
        #expect(said.last == "done")
        let missed = said.filter { $0.hasPrefix("missed") }
        #expect(missed.count == 1 && missed.allSatisfy { $0.hasPrefix("missed\tTimeline: press Your minutes\t") }, "\(missed)")
        let uncovered = said.filter { $0.hasPrefix("uncovered") }, steps = said.filter { $0.hasPrefix("step") }
        #expect(uncovered.count == 1)
        #expect(!steps.contains { $0.contains("Your minutes") })
        #expect(steps.count == AppSection.timeline.tour.count + 2 - 1, "everything else was covered")
        // The page was no different from the one before the click.
        func heights(_ what: String) -> [Substring] { said.filter { $0.contains(what) && !$0.hasPrefix("missed") }.compactMap { $0.split(separator: "\t").first { $0.hasPrefix("height") } } }
        #expect(heights("press Your minutes") == heights("press Minutes with agent activity"))
    }
}

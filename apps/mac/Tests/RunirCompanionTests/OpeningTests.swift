import SwiftUI
import Testing
import TestSupport
import RunirSources
@testable import RunirCompanion
@testable import RunirTestRun

/// What one turn of the run loop does when a section with a long list is opened: in the app's whole window, with an
/// assistive app at work, at the sizes the app is held to. No window is shown.
@Suite(.limited) @MainActor
struct OpeningTests {
    @Observable final class Selection { var section = AppSection.settings }

    private struct Window: View {
        @Bindable var selection: Selection
        let recollection: RecollectionModel
        var body: some View { ShellView(selection: $selection.section, recollection: recollection) }
    }

    /// Instructions, and not time, so that it is the same on a busy Mac. Before the rows came in steps these turns had up
    /// to 516 million here (Capture) and 527 million (Access history), and up to 113 and 105 ms in the app. It may never
    /// be 100 ms there, which is four fifths of that, and while the rows come in steps it is to be under 70, three fifths.
    enum Way: String, CaseIterable {
        /// As in the app: in steps, and all the rest at once if the main thread is kept from them for a second.
        case asInTheApp
        /// Nothing but steps, however late.
        case steps
        /// All the rest at once, as if each step were late.
        case late

        var patience: Duration { switch self { case .asInTheApp: EnvironmentValues().rowPatience; case .steps: .seconds(600); case .late: .zero } }
        var limit: UInt64 { self == .steps ? 310_000_000 : 410_000_000 }
    }

    private struct Turn { var instructions: UInt64 = 0, ms = 0.0 }

    /// The turn with the most work from `act` on until the list is whole.
    private func longest(_ stage: Stage, _ act: () -> Void) async throws -> Turn {
        var longest = Turn()
        for number in 0..<100 {
            let start = HoldWatch.workOfThisThread()
            if number == 0 { act() }
            stage.draw()
            let end = HoldWatch.workOfThisThread(), instructions = try #require(end.instructions) - (try #require(start.instructions))
            if instructions > longest.instructions { longest = Turn(instructions: instructions, ms: Double(end.time - start.time) / 1e6) }
            try await Task.sleep(for: .milliseconds(6))
        }
        return longest
    }

    @Test(.serialized, arguments: Way.allCases) func captureAndTheAccessHistoryOpenInSmallTurns(_ way: Way) async throws {
        let made = try TestRunFolder.create(path: removedAfterTest(FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)).path)
        var plan = TestRunFiller.Plan()
        (plan.events, plan.sessionRecords, plan.days, plan.reads, plan.otherApps) = (3_000, 90, 10, 30_620, 455)
        try TestRunFiller.fill(made, plan: plan)
        // There is no reader here to make it.
        _ = try await offMain { _ = try ActivityStore(directory: made.activity) }
        let launch = TestRunLaunch.testRun(made), capture = Launch.captureModel(launch)
        await capture.prepare()
        let ingest = try await Launch.coordinator(launch, capture: capture, reads: Launch.reads(launch))
        capture.coordinator = ingest
        await capture.reload()
        let selection = Selection(), quick = QuickSearch(ingest: ingest, register: { _, _ in .success({}) }) { _, _ in }
        let stage = Stage(Window(selection: selection, recollection: RecollectionModel(ingest: ingest))
            .environment(capture).environment(ingest).environment(quick).environment(\.rowPatience, way.patience), width: 1_360, height: 900)
        var said: [String] = []
        for _ in 0..<2 {
            let opening = try await longest(stage) { selection.section = .capture }
            let apps = stage.elements.count { $0.label.hasPrefix("Ask again: ") }
            _ = try await longest(stage) { selection.section = .connections }
            var found: Stage.Element?
            found = stage.elements.last { $0.role == "AXButton" && $0.label == "Access history" }
            let button = try #require(found)
            let history = try await longest(stage) { button.press() }
            let reads = stage.elements.count { $0.value == "Collapsed" }
            said.append("\(apps) apps, \(reads) reads, Capture \(opening.instructions / 1_000_000) M in \(Int(opening.ms)) ms, Access history \(history.instructions / 1_000_000) M in \(Int(history.ms)) ms")
            #expect(apps >= 20 && reads >= 20, "the lists are there")
            #expect(opening.instructions < way.limit && history.instructions < way.limit)
            _ = try await longest(stage) { selection.section = .settings }
        }
        print("The longest turns, \(way): " + said.joined(separator: "; "))
    }
}

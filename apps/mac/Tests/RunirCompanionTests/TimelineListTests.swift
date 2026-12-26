import AppKit
import Foundation
import RunirSources
import SwiftUI
import Testing
import TestSupport
@testable import RunirCompanion

/// The Timeline with a full week in it. What is drawn at once, and so can hold the window, is what is on screen.
// Building another 700-session fixture on the main actor stalls the window being timed.
@Suite(.limited, .serialized) @MainActor
struct TimelineListTests {
    /// A week's data is a great many small pieces. Giving them back on the main thread was a part of a hold of 105 ms when
    /// a reading of the Timeline came too late to be shown.
    @Test func somethingLargeIsGivenBackAwayFromTheMainThread() async throws {
        final class Large: Sendable {
            let gone: @Sendable (Bool) -> Void
            init(_ gone: @escaping @Sendable (Bool) -> Void) { self.gone = gone }
            deinit { gone(pthread_main_np() != 0) }
        }
        let (wasOnMain, sender) = AsyncStream.makeStream(of: Bool.self)
        do {
            let large = [Large { sender.yield($0) }]
            giveBackOffMain(large)
            #expect(large.count == 1)
        }
        for await onMain in wasOnMain { #expect(!onMain); break }
    }

    /// A week of invented work in 300 projects, with at least 650 rows in List view.
    private func fullWeek() throws -> StoreTimeline {
        let folder = removedAfterTest(FileManager.default.temporaryDirectory.appendingPathComponent("week-\(UUID().uuidString)", isDirectory: true))
        let store = try ActivityStore(directory: folder)
        let today = Calendar.current.startOfDay(for: .now)
        var records: [ActivityRecord] = []
        for index in 0..<700 {
            // Days before today, so that the rows do not depend on the time of day.
            let day = Calendar.current.date(byAdding: .day, value: -1 - index % 6, to: today)!
            let start = day.addingTimeInterval(Double(index / 6) * 720)
            let project = "/invented/project-\(index % 300)"
            for (minute, kind) in [(0, ActivityKind.ownerTurn), (3, .agentTurn)] {
                records.append(try ActivityRecord(source: "test", sourceReference: "\(index)-\(minute)", sessionID: "session-\(index)", kind: kind,
                                                  startMs: start.addingTimeInterval(Double(minute) * 60).milliseconds, workingFolder: project))
            }
        }
        _ = try store.ingest(records)
        for index in 0..<300 {
            try store.assignProject(Project(id: "project-\(index)", name: "Project \(index)"), toWorkingFolder: "/invented/project-\(index)")
        }
        return StoreTimeline(store: store)
    }

    private func stage(_ provider: StoreTimeline) async throws -> Stage {
        let stage = Stage(TimelineView(provider: provider, landing: .constant(nil)).font(Theme.body))
        try await stage.until { stage.has("List view") }
        try stage.press("Week")
        try await stage.until { stage.elements.contains { $0.value.contains(" sessions") || $0.label.contains("700 sessions") } }
        return stage
    }

    @Test func aFullWeekInListViewIsOpenedAndLeftWithoutHoldingTheWindow() async throws {
        let stage = try await stage(try fullWeek())
        let opening = try stage.press("List view")
        #expect(stage.has("Show strands"))
        let leaving = try stage.press("Show strands")
        #expect(opening < Stage.limit, "opening took \(Int(opening * 1000)) ms")
        #expect(leaving < Stage.limit, "leaving took \(Int(leaving * 1000)) ms")
    }

    /// A VoiceOver user hears one short line for each day, can open a day from it, and can go on to List view, which
    /// has everything. The chart does not read that list out, or build it, by itself.
    @Test func theWeekChartIsSpokenAsALineForEachDay() async throws {
        let stage = try await stage(try fullWeek())
        let yesterday = Calendar.current.date(byAdding: .day, value: -1, to: Calendar.current.startOfDay(for: .now))!
        let name = yesterday.formatted(.dateTime.weekday(.wide).day().month(.wide))
        let days = stage.elements.filter { $0.role == "AXButton" && $0.value.contains("with recorded events") }
        #expect(days.count == 7 || days.count == 6, "a day is one thing to hear: \(days.map(\.label))")
        let day = try #require(days.first { $0.label == name })
        #expect(day.value.contains("Most in Project "), "it says what the day went to: \(day.value)")
        #expect(day.value.count < 400)
        #expect(stage.elements.count < 1_500, "the list is not there as well")

        try stage.press(name)
        // Only a single day can be drawn as a river or in lanes.
        try await stage.until { stage.has("River") }
        #expect(!stage.elements.contains { $0.role == "AXButton" && $0.label == name })
    }

    /// Return on a project opens List view at its row, also when that row is far down and has not been built.
    @Test func returnOnAProjectOpensListViewAtItsRow() async throws {
        let stage = try await stage(try fullWeek())
        // The oldest day comes first in the list, and each project's last row is wanted.
        let chip = try #require(stage.elements.first { $0.role == "AXButton" && $0.label.contains("Agent last") })
        let name = try #require(chip.label.split(separator: ",").first.map(String.init))
        chip.focus()
        stage.draw()
        stage.key("\r", code: 36)
        try await stage.until { stage.has("Show strands") }
        try await stage.until { stage.visibleWords.contains { $0 == name } }
        let top = try #require(stage.scroller?.contentView.bounds.minY)
        #expect(top > 1_000, "it is far down the list, at \(top)")
    }

    /// Everything the chart used to read out is in List view, and reaches VoiceOver there.
    @Test func listViewGivesVoiceOverTheRowsTheGapsAndTheCorrection() async throws {
        let stage = try await stage(try fullWeek())
        try stage.press("List view")
        try await stage.until { stage.has("Show strands") && stage.elements.contains { $0.label.hasPrefix("This is a different project") } }
        let words = stage.elements.flatMap { [$0.label, $0.value] }
        #expect(words.contains { $0.hasPrefix("Project ") })
        #expect(words.contains { $0.contains("estimated owner min") })
    }
}

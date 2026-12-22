import Foundation
import MinniCore
import RunirSources
import RunirTestRun
import SwiftUI
import Testing
import TestSupport
@testable import RunirCompanion

/// The lists that grow: apps with a choice, reads in the access history, and one very long message. At the sizes of
/// the audit of 2026-12-16, with an assistive app reading, no single drawing of them may hold the window.
@Suite(.limited) @MainActor
struct LongListTests {
    private let limit = Stage.limit

    private func folder(_ plan: (inout TestRunFiller.Plan) -> Void) throws -> TestRunFolder {
        let base = removedAfterTest(FileManager.default.temporaryDirectory.appendingPathComponent("long-\(UUID().uuidString)", isDirectory: true))
        let made = try TestRunFolder.create(path: base.path)
        var settings = TestRunFiller.Plan()
        (settings.events, settings.sessionRecords, settings.days) = (300, 90, 10)
        plan(&settings)
        try TestRunFiller.fill(made, plan: settings)
        return made
    }

    @Test func theCaptureAppListWith465AppsIsOpenedAndSearched() async throws {
        let made = try folder { $0.otherApps = 455 }
        let model = CaptureModel(settings: CaptureSettings(directory: made.capture, unsavedStore: MemoryUnsavedStore()))
        await model.reload()
        let stage = Stage(CaptureView().environment(model))
        func shows(_ app: String) -> Bool { stage.elements.contains { $0.label.hasPrefix(app + ", ") || $0.value.hasPrefix(app + ", ") } }
        var longest = ["opening": try await stage.until { shows("App Store") }]
        // Each control says whose it is.
        #expect(stage.elements.contains { $0.role == "AXButton" && $0.label == "Ask again: App Store" })
        #expect(stage.elements.contains { $0.role == "AXMenuButton" && $0.value == "Allow" })
        for (words, wanted, gone) in [("Calculator", "Calculator", "App Store"), ("Invented App 454", "Invented App 454", "Calculator"), ("", "App Store", "Invented App 454")] {
            model.search = ""
            var typing = stage.draw()
            for letter in words {
                model.search.append(letter)
                typing = max(typing, stage.draw())
            }
            longest["typing “\(words)”"] = max(typing, try await stage.until { shows(wanted) && !shows(gone) })
        }
        for (what, seconds) in longest { #expect(seconds < limit, "\(what) took \(Int(seconds * 1000)) ms") }
    }

    /// The page comes first, then a few rows at a time and then all of them: again when the list is of something else, with
    /// the first rows at once, and not when the same list is only refreshed. Whoever has scrolled down stays where they are.
    @Test func aListGrowsInStepsUntilItIsWholeAndStaysWhole() async throws {
        struct Host: View {
            let shown: Shown
            let note: (Int) -> Void
            var body: some View {
                FirstRows(rows: shown.rows, id: shown.search) { rows in
                    let _ = note(rows.count)
                    Text("\(rows.count) rows")
                }
            }
        }
        let shown = Shown()
        var counts: [Int] = []
        let stage = Stage(Host(shown: shown) { counts.append($0) })
        try await stage.until { stage.has("500 rows") }
        func grows(from first: Int) -> Bool {
            counts.first == first && zip(counts, counts.dropFirst()).allSatisfy { $1 >= $0 && ($1 - $0 <= 6 || $1 >= 500) }
        }
        #expect(grows(from: 0), "\(counts)")
        counts = []
        shown.rows = Array(0..<501)
        try await stage.until { stage.has("501 rows") }
        #expect(counts.allSatisfy { $0 >= 500 }, "\(counts)")
        counts = []
        shown.search = "a"
        stage.draw()
        try await stage.until { stage.has("501 rows") }
        #expect(grows(from: 6), "\(counts)")
    }

    /// "Ask again" beside an app is a button to VoiceOver, says whose it is and works when it is pressed.
    @Test func voiceOverCanAskAgainForAnApp() async throws {
        let made = try folder { $0.otherApps = 2 }
        let model = CaptureModel(settings: CaptureSettings(directory: made.capture, unsavedStore: MemoryUnsavedStore()))
        await model.reload()
        let stage = Stage(CaptureView().environment(model))
        try await stage.until { (try? stage.press("Ask again: Automator")) != nil }
        await model.settleSaved()
        #expect(model.resetApps.map(\.bundleID) == ["com.apple.automator"])
    }

    @Test func aControlInAListShowsThatItHasTheKeyboard() async throws {
        let stage = Stage(HStack {
            Button("One") {}.focusable().listFocusRing()
            Button("Two") {}.focusable().listFocusRing()
        }.buttonStyle(.plain).padding(40), width: 300, height: 120)
        try await stage.until { stage.has("One") && stage.has("Two") }
        func control(_ label: String) throws -> Stage.Element { try #require(stage.elements.first { $0.label == label }) }
        #expect(try stage.accent(around: control("One")) == 0)
        try control("One").focus()
        try await stage.until { try! stage.accent(around: control("One")) > 50 }
        #expect(try stage.accent(around: control("Two")) == 0)
    }

    /// A list does not become slower with each row that has been on screen: nothing of a row stays behind.
    @Test func rowsThatHaveGoneLeaveNothingBehind() async throws {
        let made = try folder { $0.otherApps = 455 }
        let model = CaptureModel(settings: CaptureSettings(directory: made.capture, unsavedStore: MemoryUnsavedStore()))
        await model.reload()
        let stage = Stage(CaptureView().environment(model))
        try await stage.until { stage.has("Ask again: App Store") }
        let scroller = try #require(stage.scroller)
        func page(_ number: Int) { scroller.contentView.scroll(to: CGPoint(x: 0, y: 600 * CGFloat(number))); stage.draw() }
        for number in 1...3 { page(number) }
        let early = stage.viewCount
        for number in 4...20 { page(number) }
        #expect(stage.viewCount <= early + 5, "\(early) views became \(stage.viewCount)")
    }

    @Test func anAccessHistoryOf30000ReadsGrowsPageByPage() async throws {
        let made = try folder { $0.reads = 30_620 }
        let model = ConnectionsModel(source: ConnectionsSource(directory: made.capture))
        model.tab = .history
        await model.reload()
        let stage = Stage(ConnectionsView(model: model))
        var longest = stage.draw()
        // The screen starts by reading the first page again, so a page asked for meanwhile may not be added.
        while model.hasMoreReads {
            await model.loadMoreReads()
            longest = max(longest, stage.draw())
        }
        #expect(model.readCount == 30_620)
        #expect(longest < limit, "the longest page took \(Int(longest * 1000)) ms")
        let scrolling = Stage.seconds { stage.scroller?.contentView.scroll(to: CGPoint(x: 0, y: 400_000)) } + stage.draw()
        #expect(scrolling < limit, "scrolling took \(Int(scrolling * 1000)) ms")
    }

    /// As long as the text of one record can be, once in lines and once as a single line, which no line break helps to split.
    @Test(arguments: [true, false])
    func aVeryLongMessageIsShownWholeAndCutAgain(inLines: Bool) async throws {
        let activity = removedAfterTest(FileManager.default.temporaryDirectory.appendingPathComponent("message-\(UUID().uuidString)", isDirectory: true))
        let store = try ActivityStore(directory: activity)
        var text = "Invented pelican"
        while text.utf8.count < ActivityRecord.maximumTextBytes - 200 { text += (inLines ? "\n" : " ") + "The quick amber lantern sits beside a synthetic notebook." }
        text += (inLines ? "\n" : " ") + "The last invented word is cormorant."
        let record = try ActivityRecord(source: "pi", sourceReference: "long", kind: .agentTurn, startMs: Date.now.milliseconds - 60_000, text: text)
        _ = try store.ingest([record])
        let model = RecollectionModel(ingest: IngestCoordinator(store: store, adapters: []))
        await model.ingest.prepare()
        model.words = "pelican"
        await model.run()
        await model.open(try #require(store.search("pelican").first?.id))
        let stage = Stage(RecollectionView(model: model) { _ in })
        var longest = ["opening": try await stage.until { stage.has("Show all of it") }]
        let expanding = try stage.press("Show all of it")
        longest["showing all"] = max(expanding, try await stage.until { stage.has("Show only the part around the words") })
        // All of it is there: the end can be scrolled to and read.
        longest["scrolling to the end"] = try await stage.until {
            if let scroller = stage.scroller, let page = scroller.documentView {
                scroller.contentView.scroll(to: CGPoint(x: 0, y: max(0, page.frame.height - scroller.contentView.bounds.height)))
                scroller.reflectScrolledClipView(scroller.contentView)
            }
            return stage.elements.contains { $0.value.contains("cormorant") || $0.label.contains("cormorant") }
        }
        let cutting = try stage.press("Show only the part around the words")
        longest["cutting again"] = max(cutting, try await stage.until { stage.has("Show all of it") })
        for (what, seconds) in longest { #expect(seconds < limit, "\(what) took \(Int(seconds * 1000)) ms") }
    }
}

@MainActor @Observable private final class Shown {
    var rows = Array(0..<500)
    var search = ""
}

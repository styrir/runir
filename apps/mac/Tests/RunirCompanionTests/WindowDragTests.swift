import AppKit
import RunirSources
import SwiftUI
import Testing
import TestSupport
@testable import RunirCompanion

/// Only the top bar drags the window. When the whole background does, macOS works the area out again over every piece
/// of text each time anything moves, such as the spinner of a background read.
@Suite(.limited) @MainActor
struct WindowDragTests {
    @Test func theTopBarDragsTheWindowAndNothingElseDoes() async throws {
        let folder = removedAfterTest(FileManager.default.temporaryDirectory.appendingPathComponent("drag-\(UUID().uuidString)", isDirectory: true))
        let ingest = IngestCoordinator(store: try ActivityStore(directory: folder), adapters: [])
        let quick = QuickSearch(ingest: ingest, register: { _, _ in .success {} }) { _, _ in }
        let stage = Stage(VStack(spacing: 0) {
            TopBar()
            Text("Some of the page").frame(maxWidth: .infinity, maxHeight: .infinity)
        }.background(WindowChrome(isTestRun: false)).environment(ingest).environment(quick))
        try await stage.until { stage.has("Quick search") || stage.elements.contains { $0.label.hasPrefix("Quick search") } }

        #expect(!stage.window.isMovableByWindowBackground)
        let height = stage.window.contentView!.bounds.height
        func drags(_ x: CGFloat, fromTop y: CGFloat) -> Bool { stage.hit(CGPoint(x: x, y: height - y)) is WindowDragArea.Area }
        let middle = Theme.Metric.topBarHeight / 2
        #expect(drags(TopBar.trafficLightInset + 40, fromTop: middle), "on the wordmark")
        #expect(drags(500, fromTop: middle), "on the empty part")
        #expect(drags(3, fromTop: 3), "in the corner")
        #expect(!drags(500, fromTop: 400), "on the page")
        let button = try #require(stage.elements.first { $0.role == "AXButton" && $0.label.hasPrefix("Quick search") })
        let place = stage.window.convertPoint(fromScreen: CGPoint(x: button.frame.midX, y: button.frame.midY))
        #expect(!drags(place.x, fromTop: height - place.y), "on a button")
    }
}

import SwiftUI
import MinniCore

/// Window content: top bar over sidebar and the selected section.
/// Replacing a section means replacing its file in Sections/; this file does
/// not change.
struct ShellView: View {
    @Binding var selection: AppSection
    @Environment(IngestCoordinator.self) private var ingest
    @Environment(CaptureModel.self) private var capture
    let recollection: RecollectionModel
    /// The moment the Timeline is asked to show next.
    @State private var landing: Date?

    var body: some View {
        VStack(spacing: 0) {
            TopBar()
            CaptureStatusBar(model: capture)
            if let turns = ingest.turns { ForgetNoteBar(turns: turns) }
            HStack(spacing: 0) {
                Sidebar(selection: $selection)
                detail
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(Theme.canvas)
                    .tourMark("section " + selection.title)
            }
        }
        .background(Theme.canvas)
        .ignoresSafeArea(.container, edges: .top)
        .frame(minWidth: Theme.Metric.minWindowWidth, minHeight: Theme.Metric.minWindowHeight)
        .preferredColorScheme(.dark)
        .tint(Theme.accent)
    }

    private func showOnTimeline(_ moment: Date) {
        landing = moment
        selection = .timeline
    }

    @ViewBuilder private var detail: some View {
        if let turns = ingest.turns, turns.stage != nil { UnfinishedForgetView(turns: turns) } else { section }
    }

    @ViewBuilder private var section: some View {
        switch selection {
        case .recollection: RecollectionView(model: recollection, showOnTimeline: showOnTimeline)
        case .insights: InsightsView(showOnTimeline: showOnTimeline)
        case .timeline where ingest.isHidden: PlaceholderNote(text: "Removing activity…")
        case .timeline: TimelineView(provider: ingest.timeline, landing: $landing).id(ingest.finishingCapture)
        case .connections where !ingest.captureEnabled, .capture where !ingest.captureEnabled:
            SectionPage(title: selection.title) {
                PlaceholderNote(text: "Reading the capture agent’s data is on hold for this build.")
            }
        case .connections where ingest.finishingCapture || ingest.isHidden: PlaceholderNote(text: ingest.cleanupProblem ?? CaptureReadError.finishingForget.description)
        case .connections: ConnectionsView(source: ConnectionsSource(directory: capture.settings.directory), answers: ingest.answers)
        case .capture: CaptureView()
        case .settings: SettingsView()
        }
    }
}

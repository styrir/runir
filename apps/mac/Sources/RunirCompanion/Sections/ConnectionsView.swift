import AppKit
import SwiftUI

/// Who may read your activity and what they read. Read-only: registering,
/// renewing and revoking a reader stay command-line actions for now.
struct ConnectionsView: View {
    @State private var model: ConnectionsModel

    /// Reads the capture agent's folder that the app is using: the real one, or a test run's.
    init(source: ConnectionsSource = ConnectionsSource(), answers: LateAnswers = LateAnswers()) {
        _model = State(initialValue: ConnectionsModel(source: source, answers: answers))
    }

    init(model: ConnectionsModel) { _model = State(initialValue: model) }

    var body: some View {
        SectionPage(title: "Connections") {
            Segments("Show", selection: $model.tab, options: ConnectionsTab.allCases.map { ($0, $0.rawValue) }, minWidth: 100)

            switch model.tab {
            case .readers:
                ReadersList(state: model.readers)
            case .history:
                AccessHistoryList(
                    history: model.history,
                    choices: model.readerChoices,
                    readerFilter: $model.readerFilter,
                    format: model.format,
                    hasMore: model.hasMoreReads,
                    loadingMore: model.loadingMoreReads,
                    loadMoreProblem: model.loadMoreProblem,
                    loadMore: { Task { await model.loadMoreReads() } }
                )
            }
        }
        .task {
            await model.reload()
            // A reader can expire, and reads can arrive, while the screen stays open.
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(60))
                if Task.isCancelled { break }
                await model.refresh()
            }
        }
        .onChange(of: model.tab) { Task { await model.reload() } }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            Task { await model.refresh() }
        }
    }
}

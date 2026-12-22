import Foundation
import Observation

/// What one half of the screen is showing.
enum Loaded<Value: Sendable>: Sendable {
    case loading
    case ready(Value)
    case failed(String)
}

enum ConnectionsTab: String, CaseIterable, Identifiable {
    case readers = "Readers"
    case history = "Access history"
    var id: String { rawValue }
}

/// View state for the Connections screen. It only reads; there is no call here
/// that changes the registry or the log.
@MainActor @Observable
final class ConnectionsModel {
    var tab: ConnectionsTab = .readers
    var readers: Loaded<[ReaderRow]> = .loading
    /// The reads shown, with their days.
    private(set) var history: Loaded<AccessHistory> = .loading
    var reads: Loaded<[AccessRow]> {
        switch history {
        case .loading: .loading
        case .ready(let history): .ready(history.rows)
        case .failed(let why): .failed(why)
        }
    }
    /// Reader id to show reads for; nil shows every reader.
    var readerFilter: String? {
        didSet { if readerFilter != oldValue { readsTask = Task { await reloadReads() } } }
    }
    private var readsTask: Task<Void, Never>?

    /// Resolves once the reload that a filter change started has finished.
    func waitForReads() async { await readsTask?.value }
    /// The filter's choices: every registered reader, and every removed reader that still has reads.
    private(set) var readerChoices: [ReaderChoice] = []
    /// True when reads older than the ones shown exist.
    private(set) var hasMoreReads = false
    private(set) var loadingMoreReads = false

    let source: ConnectionsSource
    let format: ConnectionsFormat
    /// How many reads one page returns.
    nonisolated static let readLimit = 500

    private var nextCursor: ConnectionsSource.ReadCursor?
    private var labels: [String: String] = [:]
    /// Bumped whenever the list is started over, so a page that was slow to arrive is never added to a newer list.
    private var generation = 0
    private var pages = 0

    private let answers: LateAnswers

    init(source: ConnectionsSource = ConnectionsSource(), format: ConnectionsFormat = ConnectionsFormat(), answers: LateAnswers = LateAnswers()) {
        self.answers = answers
        self.source = source
        self.format = format
    }

    var readerRows: [ReaderRow] {
        if case .ready(let rows) = readers { rows } else { [] }
    }

    /// How many reads are shown.
    var readCount: Int {
        if case .ready(let history) = history { history.rows.count } else { 0 }
    }

    private var registryReadable: Bool {
        if case .failed = readers { false } else { true }
    }

    func reload() async {
        await reloadReaders()
        await reloadReads()
    }

    /// For the timer and for coming back to the app: the registry is re-read so a reader that has
    /// expired since shows as expired, and the newest reads are re-read too unless older pages are
    /// open, which a reload would close.
    func refresh() async {
        await reloadReaders()
        if pages <= 1 { await reloadReads() }
    }

    /// Nothing comes of it if something is hidden meanwhile.
    private func ask<T: Sendable>(_ work: @escaping @Sendable () -> T, deliver: (T) -> Void) async {
        try? await answers.ask({ await offMain(work) }, deliver: deliver)
    }

    private func reloadReaders() async {
        let source = source, format = format
        await ask({
            do { return .ready(try source.readers(format: format)) } catch { return .failed(Self.words(error, fallback: "The reader list could not be read.")) }
        }) { (loaded: Loaded<[ReaderRow]>) in readers = loaded }
    }

    func reloadReads() async {
        generation += 1
        let mine = generation
        let source = source, rows = readerRows, filter = readerFilter, readable = registryReadable, format = format
        await ask({
            Result {
                let choices = ReaderLabels.make(readers: rows, loggedIDs: try source.loggedReaderIDs(), registryReadable: readable)
                let labels = Dictionary(choices.map { ($0.id, $0.label) }, uniquingKeysWith: { first, _ in first })
                // A filter for a reader that is gone from the registry and the log cannot show anything.
                let page = try source.readsPage(readers: rows, labels: labels, readerID: filter, limit: ConnectionsModel.readLimit, registryReadable: readable)
                return (page, AccessHistory(page.rows, format: format), choices)
            }
        }) { (outcome: Result<(ConnectionsSource.ReadsPage, AccessHistory, [ReaderChoice]), Error>) in
            guard mine == generation else { return }
            switch outcome {
            case .success(let (page, shown, choices)):
                readerChoices = choices
                self.labels = Dictionary(choices.map { ($0.id, $0.label) }, uniquingKeysWith: { first, _ in first })
                history = .ready(shown)
                hasMoreReads = page.hasMore
                nextCursor = page.next
                pages = 1
                if let filter, !choices.contains(where: { $0.id == filter }) { readerFilter = nil }
            case .failure(let error):
                history = .failed(Self.words(error))
                hasMoreReads = false
                nextCursor = nil
            }
        }
    }

    /// Adds the next page of older reads under the ones shown.
    func loadMoreReads() async {
        guard hasMoreReads, !loadingMoreReads, let cursor = nextCursor, case .ready(let shown) = history else { return }
        loadingMoreReads = true
        loadMoreProblem = nil
        defer { loadingMoreReads = false }
        let mine = generation
        let source = source, rows = readerRows, filter = readerFilter, labels = labels, readable = registryReadable, format = format
        await ask({
            Result {
                let page = try source.readsPage(readers: rows, labels: labels, readerID: filter, limit: ConnectionsModel.readLimit, before: cursor, registryReadable: readable)
                return (page, AccessHistory(shown.rows + page.rows, format: format))
            }
        }) { (outcome: Result<(ConnectionsSource.ReadsPage, AccessHistory), Error>) in
            guard mine == generation else { return }
            switch outcome {
            case .success(let (page, longer)):
                history = .ready(longer)
                hasMoreReads = page.hasMore
                nextCursor = page.next
                pages += 1
            case .failure(let error):
                // Keep what is shown; say why more could not be added.
                loadMoreProblem = Self.words(error)
            }
        }
    }

    /// Set when a further page could not be read; cleared by the next successful load.
    private(set) var loadMoreProblem: String?

    nonisolated private static func words(_ error: Error, fallback: String = "The access history could not be read.") -> String {
        (error as? ConnectionsError)?.errorDescription ?? fallback
    }
}

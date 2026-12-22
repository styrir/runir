import Foundation
import Observation
import RunirSources

/// One search and what came of it. The section and the quick panel each have
/// their own. Views run it with `.task(id: model.request)`: whatever changes the
/// answer changes the request, which cancels the search under way and starts another.
@MainActor @Observable final class RecollectionModel {
    enum Outcome: Equatable {
        case nothingAsked
        case found(RecollectionResults)
        /// Nil until the explanation is there.
        case missed(RecollectionMiss?)
        /// A Forget is at work. Nothing is shown that it may be removing.
        case removing
        case failed(String)
        /// Something was removed since the last answer, which may hold it.
        /// Nothing is shown until the search has been run again.
        case outdated
        /// Nothing typed has a letter or digit, and the index has nothing else.
        case unsearchable
    }

    struct Request: Equatable {
        let words: String
        let filters: RecollectionFilters
        let limit: Int
        /// Goes up when the store has changed.
        let revision: Int
        let hidingCapture: Bool
        let isHidden: Bool
    }

    let ingest: IngestCoordinator
    var words = "" { didSet { if words != oldValue { limit = Self.page; selected = nil } } }
    var filters = RecollectionFilters() { didSet { if filters != oldValue { limit = Self.page; selected = nil } } }
    /// The result the arrow keys are on.
    var selected: String?
    private(set) var isSearching = false
    private(set) var momentProblem: String?

    /// Something read from the store, with the revision asked for before it was read.
    fileprivate struct Kept<Value> {
        let value: Value
        let revision: Int
        let hidingCapture: Bool
    }
    /// Everything here that was recorded is kept like this and seen only
    /// through `current`, also by the quick panel, which has a model of its own.
    private var result: Kept<Outcome>?
    private var opened: Kept<OpenMoment>?
    private var choices: Kept<(sources: [SourceID], projects: [Project])>?

    /// Nil while a Forget is at work, and after any removal until it is read again.
    private func current<Value>(_ kept: Kept<Value>?) -> Value? {
        guard let kept, !ingest.isHidden, kept.hidingCapture == ingest.finishingCapture, kept.revision >= ingest.timeline.lastRemoval else { return nil }
        return kept.value
    }

    /// The moment that is open.
    var moment: RecollectionMoment? { current(opened)?.moment }
    /// Its text, ready to be drawn.
    var momentText: MomentText? { current(opened)?.text }
    /// A moment is open and has to be read again before it can be shown.
    var isMomentOutdated: Bool { opened != nil && moment == nil }
    /// What there is to filter by.
    var sources: [SourceID] { current(choices)?.sources ?? [] }
    var projects: [Project] { current(choices)?.projects ?? [] }

    private static let page = 50
    private var limit = RecollectionModel.page
    /// Counts the moments asked for, so that the last one asked for is the one shown.
    private var openings = 0
    /// The words that were last searched for.
    private var searched: Request?

    init(ingest: IngestCoordinator) { self.ingest = ingest }

    private var asked: String { words.trimmingCharacters(in: CharacterSet(charactersIn: " \t\r\n")) }

    var request: Request {
        Request(words: asked, filters: filters, limit: limit, revision: ingest.timeline.revision, hidingCapture: ingest.finishingCapture, isHidden: ingest.isHidden)
    }

    var outcome: Outcome {
        if asked.isEmpty { return .nothingAsked }
        if ingest.isHidden { return .removing }
        guard let result else { return .nothingAsked }
        return current(result) ?? .outdated
    }

    // MARK: What is and is not covered

    /// Said before anything is typed.
    var scope: String {
        guard let choices = current(choices) else { return "Searches what Rúnir has read, on this Mac only." }
        guard !choices.sources.isEmpty else { return "Nothing has been read yet, so there is nothing to search." }
        let sessions = choices.sources.filter { $0 != "capture" }.map(\.title)
        let what = [sessions.isEmpty ? nil : "your prompts and agents’ replies from " + sessions.formatted(.list(type: .and).locale(Locale(identifier: "en"))),
                    sessions.count < choices.sources.count ? "text captured from the screen" : nil].compactMap(\.self)
        return (["Searches " + what.joined(separator: ", and ") + ", on this Mac only."] + [captureNote(for: filters)].compactMap(\.self))
            .joined(separator: " ")
    }

    /// Said beside the results, so that they are not taken for all there is.
    var notes: [String] {
        guard case .found(let results) = outcome else { return [] }
        return [captureNote(for: filters), RecollectionMiss.note(leftOut: results.leftOut)].compactMap(\.self)
    }

    private func captureNote(for filters: RecollectionFilters) -> String? {
        guard let sources = current(choices)?.sources else { return nil }
        return RecollectionMiss.captureNote(filters, isRead: ingest.captureEnabled, isStored: sources.contains("capture"))
    }

    func showMore() { limit += Self.page }

    // MARK: Searching

    /// Cancelling the task this runs in stops the query too.
    func run() async {
        let request = request
        if request.isHidden { return }
        func answer(_ outcome: Outcome) { result = Kept(value: outcome, revision: request.revision, hidingCapture: request.hidingCapture) }
        let isRefresh = searched.map { $0.revision != request.revision || $0.hidingCapture != request.hidingCapture } ?? true
        if isRefresh { await refresh() }
        guard !Task.isCancelled else { return }
        guard !request.words.isEmpty else {
            isSearching = false
            answer(.nothingAsked)
            searched = request
            return
        }
        // Typing: leave a moment for the next letter before asking.
        if searched?.words != request.words { try? await Task.sleep(for: .milliseconds(120)) }
        guard !Task.isCancelled else { return }
        isSearching = true
        defer { if !Task.isCancelled { isSearching = false } }
        let store = ingest.store, filter = request.filters.activityFilter()
        do {
            var leftOut: [String]?
            try await ask(request, {
                try await cancellable { cancel in
                    try store.recollect(request.words, matching: filter, limit: request.limit, isCancelled: { cancel.isCancelled })
                }
            }) { results in
                searched = request
                if !ActivityStore.canSearch(request.words) { answer(.unsearchable) }
                else if !results.matches.isEmpty { answer(.found(results)) }
                else {
                    answer(.missed(nil))
                    leftOut = results.leftOut
                }
            }
            guard let leftOut else { return }
            try await ask(request, { try await self.explain(request, leftOut: leftOut) }) { answer(.missed($0)) }
        } catch is CancellationError {
            return
        } catch {
            guard !Task.isCancelled else { return }
            searched = request
            answer(.failed("The search could not be done. " + IngestCoordinator.reason(error)))
        }
    }

    /// An answer that comes after something has changed is not shown.
    private func ask<T: Sendable>(_ request: Request, _ work: @escaping @Sendable @concurrent () async throws -> T, deliver: (T) -> Void) async throws {
        try await ingest.answers.ask({ [ingest] in
            let answer = try await work()
            await ingest.checkForget()
            return answer
        }) { if request == self.request { deliver($0) } }
        if request != self.request { throw CancellationError() }
    }

    private func refresh() async {
        let store = ingest.store, revision = ingest.timeline.revision, hidden = ingest.finishingCapture
        try? await ingest.answers.ask({
            try await offMain { (sources: try store.sourceChoices(), projects: try store.projects()) }
        }) { choices = Kept(value: $0, revision: revision, hidingCapture: hidden) }
        if let opened { await open(opened.value.moment.item.id) }
    }

    private func explain(_ request: Request, leftOut: [String]) async throws -> RecollectionMiss {
        let store = ingest.store, filters = request.filters, now = Date.now
        let coverage = try await cancellable { cancel in
            try store.searchCoverage(matching: filters.activityFilter(now: now), isCancelled: { cancel.isCancelled })
        }
        let filtered = filters != RecollectionFilters()
        let outside = filtered ? try await cancellable { cancel in
            try !store.recollect(request.words, limit: 1, isCancelled: { cancel.isCancelled }).matches.isEmpty
        } : false
        let knowledge = await ingest.captureKnowledge()
        let days = try await days(of: filters.time.range(now: now) ?? Self.extent(of: coverage))
        var projectName: String?
        if case .project(let id) = filters.project { projectName = projects.first { $0.id == id }?.name ?? id }
        return RecollectionMiss(
            words: request.words, filters: filters, projectName: projectName, coverage: coverage, days: days, capture: knowledge,
            reading: ingest.readingNote, problem: ingest.problem, leftOut: leftOut, foundOutsideFilters: outside, now: now)
    }

    /// The whole days of everything that is stored, for a search of any time.
    private static func extent(of coverage: SearchCoverage) -> Range<Date>? {
        guard let first = coverage.sources.map(\.recordedMs.lowerBound).min(), let last = coverage.sources.map(\.recordedMs.upperBound).max() else { return nil }
        func date(_ ms: Int64) -> Date { Date(timeIntervalSince1970: Double(ms) / 1000) }
        return RecollectionFilters.Time.days(date(first), date(last)).range()
    }

    private func days(of range: Range<Date>?) async throws -> [TimelineDay]? {
        guard let range else { return [] }
        let count = Calendar.current.dateComponents([.day], from: range.lowerBound, to: range.upperBound).day ?? .max
        guard count <= RecollectionMiss.maximumDays else { return nil }
        return try await ingest.timeline.timeline(in: range).days
    }

    // MARK: The moment

    func open(_ id: String) async {
        let words = asked
        openings += 1
        let opening = openings
        momentProblem = nil
        do {
            try await ingest.answers.ask({ [ingest] in try await Self.read(id, words: words, from: ingest) }) { found in
                guard opening == openings else { return }
                opened = found
                if found == nil { momentProblem = "That moment has been removed." }
            }
        } catch is CancellationError {
            // Hidden meanwhile, or nobody waits for it any more.
        } catch {
            guard opening == openings else { return }
            opened = nil
            momentProblem = "That moment could not be read. " + IngestCoordinator.reason(error)
        }
    }

    private static func read(_ id: String, words: String, from ingest: IngestCoordinator) async throws -> Kept<OpenMoment>? {
        let store = ingest.store
        while true {
            let revision = ingest.timeline.revision, hidden = ingest.finishingCapture
            let found = try await offMain { try store.moment(id, words: words).map(OpenMoment.init) }
            await ingest.checkForget()
            // Read again if something was removed meanwhile: it may be in what was read.
            if revision >= ingest.timeline.lastRemoval, hidden == ingest.finishingCapture {
                return found.map { Kept(value: $0, revision: revision, hidingCapture: hidden) }
            }
            try Task.checkCancellation()
        }
    }

    func closeMoment() {
        openings += 1
        opened = nil
        momentProblem = nil
    }
}

private struct OpenMoment: Sendable {
    let moment: RecollectionMoment
    let text: MomentText

    init(_ moment: RecollectionMoment) {
        self.moment = moment
        text = MomentText(moment.item.text)
    }
}

/// The text of a moment as it is drawn: first the part around the words, and all of it in pieces, of which only those
/// on screen are drawn. Worked out once, off the main thread. A class, so that a redraw does not compare the pieces.
final class MomentText: Sendable {
    /// Enough to fill the window. Much more takes noticeably long to lay out at once.
    private static let firstCharacters = 4_000
    /// Some ten lines of the window. Each piece costs something to draw, whatever its length, so not one for each line.
    private static let pieceCharacters = 1_000

    let isEmpty: Bool
    let isWhole: Bool
    let beginning: [MarkedText]
    let all: [MarkedText]

    init(_ text: MarkedText) {
        let cut = text.cut(to: Self.firstCharacters)
        isEmpty = text.runs.isEmpty
        isWhole = cut.isWhole
        beginning = cut.text.pieces(atMost: Self.pieceCharacters)
        all = cut.isWhole ? beginning : text.pieces(atMost: Self.pieceCharacters)
    }
}

extension RecollectionModel.Kept: Sendable where Value: Sendable {}

/// Runs blocking work off the main thread and tells it when the task that waits for it is cancelled.
private func cancellable<T: Sendable>(_ work: @escaping @Sendable (CancelFlag) throws -> T) async throws -> T {
    let flag = CancelFlag()
    return try await withTaskCancellationHandler {
        try await offMain { try work(flag) }
    } onCancel: {
        flag.cancel()
    }
}

extension RecollectionMatch {
    /// Why this was found: how closely the words match, and where they were.
    var why: String {
        let how = switch precision {
        case .phrase: "Exact phrase"
        case .words: "Exact words"
        case .wordsWithoutSymbols: "Same words, without the symbols"
        case .beginnings: "Beginning of a word"
        }
        let places = item.places.map { place in
            switch place {
            case .title: "Window title"
            case .address: "Address"
            case .text: item.kind.title
            }
        }
        return ([how] + places).joined(separator: " · ")
    }
}

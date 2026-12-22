import Foundation
import Observation
import RunirSources

@MainActor @Observable final class StoreTimeline {
    private let store: ActivityStore
    private let cache: TimelineCache
    let answers: LateAnswers
    /// Makes a change in the window's turn. Nil without a window.
    @ObservationIgnored var turns: WindowTurn?
    /// Nil before the first look, and then nothing is said. A window looks before it shows anything.
    var sessions: SessionCoverage? { state.map { SessionCoverage(bySource: $0.coverage) } }
    func isUnread(_ time: Range<Date>) -> Bool { sessions?.isUnread(time) ?? false }
    func mayBeIncomplete(_ time: Range<Date>) -> Bool { sessions?.mayBeIncomplete(time) ?? false }

    /// Goes up when the store has changed. Nobody knows what, so everything on the screen asks again.
    private(set) var revision = 0
    /// The revision at which records were last deleted. Whatever a screen keeps
    /// from before it may hold their text, and must not be drawn again.
    private(set) var lastRemoval = 0
    private(set) var state: StoreState?
    private let readState: @Sendable (ActivityStore) throws -> StoreState
    private var looks = 0
    private var latestLook = 0

    /// Everything that is kept from before is out of date when this returns, also in a task that was cancelled: what is
    /// shown next may be what a Forget has removed. Asks the store nothing, so a busy one does not hold it up.
    func dropKept() async {
        tell(removed: true)
        await cache.invalidate()
    }

    func foldersWithoutProject() async -> Int? { try? await offMain { [store] in try store.foldersWithoutProject() } }

    /// Looks at the store, and tells the screens if somebody has changed it.
    func publish() async {
        looks += 1
        let look = looks
        guard let found = try? await offMain({ [store, readState] in try readState(store) }) else { return }
        // A slow look does not take back what a later one saw.
        guard look > latestLook else { return }
        latestLook = look
        let last = state
        if last != found { state = found }
        if last?.version != found.version { tell(removed: last?.removals != found.removals) }
    }

    private func tell(removed: Bool) {
        revision += 1
        if removed { lastRemoval = revision }
    }

    /// Tests have something happen while `readState` reads.
    init(store: ActivityStore, answers: LateAnswers = LateAnswers(),
         readState: @escaping @Sendable (ActivityStore) throws -> StoreState = { try $0.state() }) {
        self.store = store
        self.readState = readState
        self.answers = answers
        cache = TimelineCache(store: store)
    }

    func invalidate() async {
        await cache.invalidate()
        tell(removed: false)
    }

    @concurrent func correctionChoices(for stretch: TimelineStretch) async throws -> (folders: [String], projects: [Project]) {
        let folders = try store.recordedFolders(for: stretch)
        let projects = try store.projects().filter {
            $0.id != stretch.projectID && $0.id != "other" && $0.id != "unattributed"
        }
        return (folders, projects)
    }

    func correct(_ stretch: TimelineStretch, folder: String, projectID: String) async throws {
        let correct: @Sendable (ActivityStore) async throws -> Void = { store in
            try await offMain { try store.correct(stretch, folder: folder, projectID: projectID) }
        }
        if let turns { try await turns.change(correct) } else { try await correct(store) }
        await invalidate()
    }

    /// Hands over the days and their words, unless something is hidden before they come.
    func show(_ range: Range<Date>, deliver: (TimelineData, TimelineWords) -> Void) async throws {
        try await answers.ask({ [self] in
            let data = try await timeline(in: range)
            return await (data, offMain { TimelineWords(data) })
        }) { deliver($0.0, $0.1) }
    }

    nonisolated func timeline(in range: Range<Date>) async throws -> TimelineData {
        let now = Date.now
        var days: [TimelineDay] = []
        var date = range.lowerBound
        while date < range.upperBound {
            let day = try await cache.day(containing: date, asOf: now)
            days.append(day)
            date = day.extent.upperBound
        }
        let names = try store.projects().map { ($0.id, $0.name) }
        return try await TimelineData(days: days, names: Dictionary(names, uniquingKeysWith: { first, _ in first }),
                                      colorSlots: cache.colorSlots(for: days))
    }
}

private func agentTime(_ minutes: Int) -> String {
    "\(minutes.formatted()) \(minutes == 1 ? "minute" : "minutes") with agent activity"
}

struct TimelineData: Sendable {
    let days: [TimelineDay]
    let names: [String: String]
    let projects: [String]
    let colorSlots: [String: Int]
    let active: Int
    let owner: Int
    let agent: Int
    let agentProjectSum: Int
    let parallel: Int
    let sessions: Int

    init(days: [TimelineDay] = [], names: [String: String] = [:], colorSlots: [String: Int] = [:]) {
        self.colorSlots = colorSlots
        self.days = days
        self.names = names
        active = days.reduce(0) { $0 + $1.summary.activeWallClockMinutes }
        owner = days.reduce(0) { $0 + $1.summary.estimatedOwnerWallClockMinutes }
        agent = days.reduce(0) { $0 + $1.summary.agentMinutesTouched }
        agentProjectSum = days.reduce(0) { $0 + $1.summary.agentProjectMinutesTouched }
        parallel = days.reduce(0) { $0 + $1.summary.parallelProjectAgentMinutes }
        sessions = Set(days.flatMap { $0.summary.sessions }).count
        var weight: [String: Int] = [:]
        for day in days {
            for stretch in day.stretches {
                let a = stretch.activity
                weight[stretch.projectID, default: 0] += a.estimatedOwnerMinutes + a.agentMinutesTouched + a.captureMinutes
            }
        }
        projects = weight.keys.sorted {
            let a = weight[$0]!, b = weight[$1]!
            return a == b ? $0 < $1 : a > b
        }
    }

    var summary: String {
        let totals = "\(active.formatted()) min with recorded events   ·   \(owner.formatted()) estimated owner min including time after prompts   ·   \(agentTime(agent))   ·   \(sessions.formatted()) \(sessions == 1 ? "session" : "sessions")"
        let overlap = parallel > 0
            ? "\nAgents ran in multiple projects for \(parallel.formatted()) min. The \(agentProjectSum.formatted()) min project sum counts those overlaps."
            : ""
        return totals + overlap
    }

    func name(_ id: String) -> String { names[id] ?? (id == "unattributed" ? "Unattributed" : id) }

    func last(_ id: String) -> (actor: String, owner: Date?, agent: Date?)? {
        let history = days.reversed().compactMap { $0.lastActivity[id] }
        guard let last = history.first else { return nil }
        let actor: String = switch last.kind {
        case .ownerTurn: "You"
        case .agentTurn, .toolCall, .subagentWork: "Agent"
        default: "Capture"
        }
        return (actor, history.compactMap(\.lastOwnerPrompt).first, history.compactMap(\.lastAgentActivity).first)
    }
}

extension TimelineDay {
    /// Coverage starts at local midnight and stops at the observation cutoff.
    var unloaded: Range<Date>? {
        let cutoff = loadedExtent?.upperBound ?? extent.lowerBound
        return cutoff < extent.upperBound ? cutoff..<extent.upperBound : nil
    }

    /// Beside the day's row in the week view.
    var activeMinutesLabel: String { "\(summary.activeWallClockMinutes.formatted()) min" }
}

extension TimelineGap.Presence {
    var label: String {
        switch self {
        case .unknown: "Presence unknown"
        case .awake(let reason): "\(reason) · Awake"
        case .gap(let reason): "\(reason) · Capture gap"
        }
    }
}

extension TimelineGap {
    var label: String {
        guard absenceKnown else { return "Session activity unknown" }
        return estimatedOwnerMinutes > 0 ? reason : "No session activity"
    }
}

extension TimelineActivity {
    var uncertainProject: Bool {
        attributions.isEmpty || (minimumConfidence ?? 0) < 1
    }

    var details: String {
        let sources = sourceCounts.keys.map(\.rawValue).sorted().joined(separator: ", ")
        let capture = captureMinutes > 0 ? " · \(captureMinutes.formatted()) capture min" : ""
        let confidence = !attributions.isEmpty && uncertainProject ? " · Uncertain project" : ""
        let count = sessions.count
        return "\(estimatedOwnerMinutes.formatted()) estimated owner min · \(agentTime(agentMinutesTouched))\(capture) · \(sources) · \(count.formatted()) \(count == 1 ? "session" : "sessions")\(confidence)"
    }
}

struct TimelineRow: Identifiable, Sendable {
    let extent: Range<Date>
    let stretch: TimelineStretch?
    var project: String? { stretch?.projectID }
    let detail: String
    var id: ID { ID(start: extent.lowerBound, project: project) }
    var isMoment: Bool { extent.isEmpty }

    func intersects(_ slice: Range<Date>) -> Bool {
        isMoment ? slice.contains(extent.lowerBound) : extent.overlaps(slice)
    }

    struct ID: Hashable {
        let start: Date
        let project: String?
    }

    static func rows(for day: TimelineDay) -> [Self] {
        var rows = day.stretches.map { Self(extent: $0.extent, stretch: $0, detail: $0.activity.details) }
        for slice in day.slices where slice.unattributedCapture.captureMinutes > 0 {
            rows.append(Self(extent: slice.extent, stretch: nil, detail: slice.unattributedCapture.details))
        }
        return rows.sorted { $0.extent.lowerBound < $1.extent.lowerBound }
    }
}

/// What List view and VoiceOver get for the days that are drawn, worked out once when they are read and not while
/// drawing.
struct TimelineWords: Sendable {
    /// A stretch of time without sessions, or not loaded.
    struct Coverage: Identifiable, Sendable {
        let id: Int
        let extent: Range<Date>
        let text: String
    }

    /// The chart in words: what a VoiceOver user hears for a day.
    struct Spoken: Identifiable, Sendable {
        let day: Date
        let text: String
        var id: Date { day }
    }

    var rows: [TimelineRow] = []
    var coverage: [Coverage] = []
    var spoken: [Spoken] = []

    init() {}

    init(_ data: TimelineData) {
        rows = data.days.flatMap(TimelineRow.rows)
        for day in data.days {
            for gap in day.gaps {
                for segment in gap.segments {
                    coverage.append(Coverage(id: coverage.count, extent: segment.extent, text: gap.label + " · " + segment.presence.label))
                }
            }
            if let tail = day.unloaded { coverage.append(Coverage(id: coverage.count, extent: tail, text: "Not loaded")) }
        }
        spoken = data.days.map { Spoken(day: $0.extent.lowerBound, text: Self.say($0, data)) }
    }

    /// The projects named for a day. The rest are counted.
    private static let named = 3

    private static func say(_ day: TimelineDay, _ data: TimelineData) -> String {
        guard day.loadedExtent != nil else { return "Not loaded" }
        let summary = day.summary
        guard summary.activeWallClockMinutes > 0 else { return "No recorded events" }
        var minutes: [String: (owner: Int, agent: Int, all: Int)] = [:]
        for stretch in day.stretches {
            let a = stretch.activity, old = minutes[stretch.projectID] ?? (0, 0, 0)
            minutes[stretch.projectID] = (old.owner + a.estimatedOwnerMinutes, old.agent + a.agentMinutesTouched,
                                          old.all + a.estimatedOwnerMinutes + a.agentMinutesTouched + a.captureMinutes)
        }
        let order = minutes.sorted { ($1.value.all, $0.key) < ($0.value.all, $1.key) }
        let most = order.prefix(named).map { id, time in
            "\(data.name(id)), \(time.owner.formatted()) estimated owner min and \(agentTime(time.agent))"
        }
        var parts = ["\(summary.activeWallClockMinutes.formatted()) min with recorded events, \(summary.estimatedOwnerWallClockMinutes.formatted()) estimated owner min, \(agentTime(summary.agentMinutesTouched))"]
        if !most.isEmpty { parts.append("Most in " + most.joined(separator: "; ")) }
        if order.count > named { parts.append("\((order.count - named).formatted()) more \(order.count - named == 1 ? "project" : "projects")") }
        return parts.joined(separator: ". ") + "."
    }
}

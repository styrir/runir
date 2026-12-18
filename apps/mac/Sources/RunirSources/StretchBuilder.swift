import Foundation

/// A snapshot in one fixed time zone. Recreate after a time-zone change.
/// Use TimelineCache for a live store, or replace whole days and feed deltas.
public struct StretchBuilder: Sendable {
    public static let defaultOwnerWindowMinutes = 5
    public static let defaultPauseMinutes = 5

    public enum SnapshotError: Error, Equatable {
        case expectedLocalMidnights
    }

    public enum PromptOrigin: Hashable, Sendable {
        case owner, app, parentAgent, automated, unknown

        /// What the adapter found, if it said. Otherwise only classify
        /// explicit metadata. A client name does not identify an author.
        public static func inferred(from record: ActivityRecord) -> Self {
            if let origin = record.promptOrigin {
                switch origin {
                case .parentAgent: return .parentAgent
                case _ where record.isAutomatedPrompt: return .automated
                case .typed: return .owner
                case .app: return .app
                case .unknown: return .unknown
                }
            }
            for value in [record.detail, record.startedFrom].compactMap({ $0?.lowercased() }) {
                switch value.replacingOccurrences(of: "_", with: "-").replacingOccurrences(of: " ", with: "-") {
                case "parent-agent", "subagent": return .parentAgent
                case "delegated-task", "task-notification", "scheduled", "scheduled-run", "batch", "batch-run", "automated": return .automated
                default: break
                }
            }
            let entry = record.startedFrom?.lowercased() ?? ""
            if entry == "app" || entry == "sdk" || entry.hasPrefix("sdk-") { return .app }
            return .unknown
        }

        var counts: Bool { self != .parentAgent && self != .automated }
    }

    private struct Event: Equatable, Sendable {
        let id: String
        /// The name it is counted under. Its session keeps the source's own.
        let source: SourceID
        let session: TimelineSession?
        let attribution: ProjectAttribution?
        let kind: ActivityKind
        let origin: PromptOrigin?
        let entry: String?
        let reason: String?
        let start: Int64
        let end: Int64

        var agent: Bool { kind == .agentTurn || kind == .toolCall || kind == .subagentWork }
        var capture: Bool { kind == .screenText || kind == .clipboard || kind == "audio" }
        var log: Bool { kind == .presence || kind == .gap }
        var project: String { attribution?.projectID ?? "unattributed" }

        func overlaps(_ range: Range<Date>) -> Bool {
            start < range.upperBound.milliseconds && (end > range.lowerBound.milliseconds || start >= range.lowerBound.milliseconds)
        }
    }

    let calendar: Calendar
    private let ownerWindowMinutes: Int
    private let pause: TimeInterval
    private let promptOrigin: @Sendable (ActivityRecord) -> PromptOrigin
    private var events: [Date: [String: Event]] = [:]
    private var index: [String: [Date]] = [:]
    private var spans: [String: Event] = [:]
    private var loaded: Set<Date> = []
    private var cache: [Date: TimelineDay] = [:]

    /// Estimate five clock minutes starting with the prompt minute. A newer
    /// prompt takes over immediately. A stopped sample cuts the estimate
    /// short but cannot erase the prompt's own minute.
    public init(
        timeZone: TimeZone = .current, ownerWindowMinutes: Int = defaultOwnerWindowMinutes,
        pauseMinutes: Int = defaultPauseMinutes,
        promptOrigin: @escaping @Sendable (ActivityRecord) -> PromptOrigin = PromptOrigin.inferred
    ) {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        self.calendar = calendar
        self.ownerWindowMinutes = max(1, ownerWindowMinutes)
        pause = Double(max(1, pauseMinutes)) * 60
        self.promptOrigin = promptOrigin
    }

    /// Replace the store snapshot for complete local days, including empty
    /// days. Unlike a delta, this establishes where gaps can be reported.
    public mutating func replace(range: Range<Date>, with records: [ActivityRecord]) throws {
        guard calendar.startOfDay(for: range.lowerBound) == range.lowerBound,
              calendar.startOfDay(for: range.upperBound) == range.upperBound else {
            throw SnapshotError.expectedLocalMidnights
        }
        var date = range.lowerBound
        var removed = Set(spans.values.filter { $0.overlaps(range) }.map(\.id))
        while date < range.upperBound {
            if let previous = events[date] { removed.formUnion(previous.keys) }
            loaded.insert(date)
            cache[date] = nil
            date = calendar.dateInterval(of: .day, for: date)!.end
        }
        update(records, removing: removed)
    }

    /// Apply changes by ID, including transfers between local days. Delta
    /// records alone do not establish that all sessions have been loaded.
    public mutating func update(_ records: [ActivityRecord], removing ids: Set<String> = []) {
        for id in ids { remove(id) }
        for record in records {
            let prompt = record.kind == .ownerTurn
            let log = record.kind == .presence || record.kind == .gap
            let event = Event(
                id: record.id, source: record.source.shown(startedFrom: record.startedFrom),
                session: record.sessionID.map { TimelineSession(source: record.source, id: $0) },
                attribution: record.project, kind: record.kind, origin: prompt ? promptOrigin(record) : nil,
                entry: prompt ? record.startedFrom : nil, reason: log ? record.detail : nil,
                start: record.startMs, end: record.endMs)
            if let key = index[event.id]?.first, events[key]?[event.id] == event { continue }
            remove(event.id)
            if log && record.source != "capture" { continue }
            // Avoid expanding arbitrarily long log intervals into one copy
            // per day. Only exceptional multi-day spans need an overlap test.
            if record.end.timeIntervalSince(record.start) > 86_400 || record.start < .distantPast || record.start > .distantFuture {
                spans[event.id] = event
                for (key, day) in cache where event.overlaps(day.extent) { cache[key] = nil }
                continue
            }
            var day = calendar.startOfDay(for: record.start)
            repeat {
                events[day, default: [:]][event.id] = event
                index[event.id, default: []].append(day)
                cache[day] = nil
                day = calendar.dateInterval(of: .day, for: day)!.end
            } while day.milliseconds < event.end
        }
    }

    private mutating func remove(_ id: String) {
        for key in index.removeValue(forKey: id) ?? [] {
            events[key]?[id] = nil
            cache[key] = nil
        }
        if let old = spans.removeValue(forKey: id) {
            for (key, day) in cache where old.overlaps(day.extent) { cache[key] = nil }
        }
    }

    public mutating func day(containing date: Date, asOf: Date = .now) -> TimelineDay {
        let start = calendar.startOfDay(for: date)
        let extent = start..<calendar.dateInterval(of: .day, for: date)!.end
        let until = max(start, min(asOf, .now, extent.upperBound))
        if let day = cache[start], until == extent.upperBound { return day }
        let range = start..<until
        let snapshot = loaded.contains(start) && !range.isEmpty ? range : nil
        var input = Array(events[start, default: [:]].values)
        input += spans.values.filter { $0.overlaps(extent) }
        let day = build(extent, snapshot, until, input)
        if until == extent.upperBound { cache[start] = day }
        return day
    }

    private func build(_ extent: Range<Date>, _ snapshot: Range<Date>?, _ until: Date, _ input: [Event]) -> TimelineDay {
        let start = extent.lowerBound.milliseconds
        let end = until.milliseconds
        let length = Int((end - start + 59_999) / 60_000)
        func date(_ ms: Int64) -> Date { Date(timeIntervalSince1970: Double(ms) / 1000) }
        func time(_ minute: Int) -> Date { min(until, extent.lowerBound.addingTimeInterval(Double(minute) * 60)) }
        func slice(_ offset: Int, _ width: Int) -> TimelineSlice {
            TimelineSlice(extent: time(offset)..<time(offset + width))
        }
        func minutes(_ lo: Int64, _ hi: Int64) -> Range<Int> {
            let first = Int((lo - start) / 60_000)
            return first..<max(first + 1, Int((hi - start + 59_999) / 60_000))
        }

        var samples = [TimelineGap.Presence?](repeating: nil, count: length)
        var ordered: [(event: Event, begin: Int64, finish: Int64)] = []
        var clipped = 0, excluded = 0, turns = 0
        var unknown: [ActivityKind: Int] = [:]
        var uncertainMinutes = Set<Int>()
        for event in input where event.start < end && start < end {
            let lo = max(start, event.start), hi = min(end, event.end)
            if event.log {
                guard let label = event.reason?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !label.isEmpty, label.lowercased() != "unknown" else { continue }
                let sample: TimelineGap.Presence = event.kind == .presence ? .awake(label) : .gap(label)
                for minute in minutes(lo, hi) {
                    samples[minute] = (samples[minute] ?? sample) == sample ? sample : .unknown
                }
            } else if event.origin != nil {
                if event.start >= start { ordered.append((event, lo, lo)) }
            } else if event.agent && Double(event.end) - Double(event.start) > 6 * 3_600_000 {
                // A completion after a long suspension is not continuous work.
                // Keep just the two observed endpoints, in their own days.
                clipped += 1
                uncertainMinutes.formUnion(minutes(lo, hi))
                if event.start >= start { ordered.append((event, lo, lo)) }
                if event.end <= end { ordered.append((event, hi - 1, hi)) }
            } else if event.agent || event.capture {
                ordered.append((event, lo, hi))
            } else {
                unknown[event.kind, default: 0] += 1
                uncertainMinutes.formUnion(minutes(lo, hi))
            }
        }
        ordered.sort { ($0.begin, $0.event.id) < ($1.begin, $1.event.id) }
        var rows: [Int: TimelineSlice] = [:]
        var last: [String: TimelineDay.LastActivity] = [:]
        var sessionMinutes = Set<Int>()
        var byOrigin: [PromptOrigin: Int] = [:]
        var byEntry: [String?: Int] = [:]
        var stretches: [TimelineStretch] = []
        var latest: [String: Int] = [:]

        // Traverse prompts backwards so an earlier estimate cannot reclaim a
        // minute after a newer prompt, even if that newer window was stopped.
        var nextPrompt = length
        var windows: [String: Range<Int>] = [:]
        for (event, begin, _) in ordered.reversed() {
            guard let origin = event.origin else { continue }
            guard origin.counts else { excluded += 1; continue }
            turns += 1
            let first = Int((begin - start) / 60_000)
            let limit = first + min(ownerWindowMinutes, nextPrompt - first)
            var stop = first
            while stop < limit && samples[stop]?.stopsOwner != true { stop += 1 }
            // A prompt is direct evidence. The minute log can be a minute out.
            if stop == first && first < limit { stop += 1 }
            windows[event.id] = first..<stop
            byOrigin[origin, default: 0] += stop - first
            byEntry[event.entry, default: 0] += stop - first
            nextPrompt = first
        }

        for (event, begin, finish) in ordered {
            let project = event.project
            let separate = event.capture && project == "unattributed"
            let touched = minutes(begin, finish)
            let observed = Set(touched)
            if !event.capture { sessionMinutes.formUnion(observed) }
            let owners = windows[event.id] ?? 0..<0
            var contribution = TimelineActivity()
            for offset in stride(from: touched.lowerBound / 5 * 5, to: max(touched.upperBound, owners.upperBound), by: 5) {
                let block = offset..<(offset + 5)
                let part = observed.intersection(block)
                var activity = TimelineActivity()
                activity.owners = Set(owners.clamped(to: block))
                if event.origin == .owner { activity.confirmed = activity.owners }
                if part.isEmpty && activity.owners.isEmpty { continue }
                activity.records[event.source] = [event.id]
                if let attribution = event.attribution { activity.attributions.insert(attribution) }
                if let session = event.session { activity.sessions.insert(session) }
                if event.agent { activity.agents = part }
                if event.capture { activity.captures = part }
                if separate {
                    rows[offset, default: slice(offset, 5)].unattributedCapture.merge(activity)
                } else {
                    rows[offset, default: slice(offset, 5)].projects[project, default: TimelineActivity()].merge(activity)
                    contribution.merge(activity)
                }
            }
            guard !separate else { continue }
            let first = date(begin)
            let final = date(finish)
            if let i = latest[project], first.timeIntervalSince(stretches[i].extent.upperBound) < pause {
                let old = stretches[i].extent
                stretches[i].extent = min(first, old.lowerBound)..<max(final, old.upperBound)
                stretches[i].activity.merge(contribution)
            } else {
                latest[project] = stretches.count
                stretches.append(.init(projectID: project, extent: first..<final, activity: contribution))
            }
            guard event.origin?.counts != false else { continue }
            let prior = last[project]
            let wins = final >= (prior?.time ?? .distantPast)
            last[project] = .init(
                recordID: wins ? event.id : prior!.recordID, time: wins ? final : prior!.time,
                kind: wins ? event.kind : prior!.kind,
                lastOwnerPrompt: event.origin != nil ? first : prior?.lastOwnerPrompt,
                lastAgentActivity: event.agent ? max(final, prior?.lastAgentActivity ?? .distantPast) : prior?.lastAgentActivity)
        }

        var drawing: [Int: TimelineSlice] = [:]
        var total = TimelineSlice(extent: extent)
        let offsets = rows.keys.sorted()
        for offset in offsets {
            let row = rows[offset]!
            let quarter = offset / 15 * 15
            drawing[quarter, default: slice(quarter, 15)].merge(row)
            total.merge(row)
        }
        func segments(_ range: Range<Int>) -> [TimelineGap.Segment] {
            var result: [TimelineGap.Segment] = []
            var m = range.lowerBound
            while m < range.upperBound {
                let first = m, sample = samples[m] ?? .unknown
                repeat { m += 1 } while m < range.upperBound && (samples[m] ?? .unknown) == sample
                result.append(.init(extent: time(first)..<time(m), presence: sample))
            }
            return result
        }
        let all = total.activity
        var gaps: [TimelineGap] = []
        var m = 0
        while snapshot != nil && m < length {
            if sessionMinutes.contains(m) { m += 1; continue }
            let first = m
            repeat { m += 1 } while m < length && !sessionMinutes.contains(m)
            if first == 0 || m == length || time(m).timeIntervalSince(time(first)) >= pause {
                gaps.append(.init(extent: time(first)..<time(m), segments: segments(first..<m),
                                  absenceKnown: uncertainMinutes.isDisjoint(with: first..<m),
                                  estimatedOwnerMinutes: all.owners.intersection(first..<m).count))
            }
        }

        var presence = all.captures
        for (minute, sample) in samples.enumerated() {
            if case .awake = sample { presence.insert(minute) }
        }
        let projects = total.projects.values
        let agentMinutes = projects.flatMap(\.agents)
        let summary = TimelineDay.Summary(
            sessions: all.sessions, ownerTurns: turns, excludedPrompts: excluded, unknownKinds: unknown,
            clippedAgentRecords: clipped,
            projectIDs: Set(total.projects.keys).subtracting(["other", "unattributed"]), sources: Set(all.records.keys),
            activeWallClockMinutes: sessionMinutes.union(all.captures).count, sessionWallClockMinutes: sessionMinutes.count,
            presenceMinutes: presence.count, unattributedCaptureMinutes: total.unattributedCapture.captureMinutes,
            estimatedOwnerWallClockMinutes: all.estimatedOwnerMinutes,
            uncertainOwnerWallClockMinutes: all.uncertainOwnerMinutes,
            estimatedOwnerProjectMinutes: projects.reduce(0) { $0 + $1.estimatedOwnerMinutes },
            uncertainOwnerProjectMinutes: projects.reduce(0) { $0 + $1.uncertainOwnerMinutes },
            ownerMinutesByOrigin: byOrigin, ownerMinutesByStartedFrom: byEntry,
            agentMinutesTouched: all.agentMinutesTouched, agentProjectMinutesTouched: agentMinutes.count,
            parallelProjectAgentMinutes: Dictionary(grouping: agentMinutes, by: { $0 }).values.count { $0.count > 1 })
        return TimelineDay(
            extent: extent, loadedExtent: snapshot, summary: summary, slices: offsets.map { rows[$0]! },
            drawingSlices: drawing.keys.sorted().map { drawing[$0]! }, stretches: stretches, gaps: gaps,
            presence: segments(0..<length), lastActivity: last)
    }
}

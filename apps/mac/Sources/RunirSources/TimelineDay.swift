import Foundation

public struct TimelineSession: Hashable, Sendable {
    public let source: SourceID
    public let id: String
}

/// Count each clock minute once in this activity, even with simultaneous sessions.
public struct TimelineActivity: Equatable, Sendable {
    public internal(set) var sessions: Set<TimelineSession> = []
    public internal(set) var attributions: Set<ProjectAttribution> = []
    public var minimumConfidence: Double? { attributions.map(\.confidence).min() }
    var records: [SourceID: Set<String>] = [:]
    var owners: Set<Int> = []
    var confirmed: Set<Int> = []
    var agents: Set<Int> = []
    var captures: Set<Int> = []

    /// Distinct supporting records. A record can support several slices, so
    /// use the aggregate's counts instead of adding those of its children.
    public var sourceCounts: [SourceID: Int] { records.mapValues(\.count) }
    public var estimatedOwnerMinutes: Int { owners.count }
    public var uncertainOwnerMinutes: Int { owners.subtracting(confirmed).count }
    /// Minutes touched by a reply, tool call or subagent, even for a moment.
    public var agentMinutesTouched: Int { agents.count }
    public var agentMinutes: Int { agentMinutesTouched }
    public var captureMinutes: Int { captures.count }

    mutating func merge(_ other: Self) {
        sessions.formUnion(other.sessions)
        attributions.formUnion(other.attributions)
        for (source, ids) in other.records { records[source, default: []].formUnion(ids) }
        owners.formUnion(other.owners)
        confirmed.formUnion(other.confirmed)
        agents.formUnion(other.agents)
        captures.formUnion(other.captures)
    }
}

public struct TimelineSlice: Equatable, Sendable {
    public let extent: Range<Date>
    public internal(set) var projects: [String: TimelineActivity] = [:]
    public internal(set) var unattributedCapture = TimelineActivity()

    /// Distinct across projects, including unattributed capture.
    public var activity: TimelineActivity {
        projects.values.reduce(into: unattributedCapture) { $0.merge($1) }
    }

    mutating func merge(_ other: Self) {
        for (id, activity) in other.projects { projects[id, default: TimelineActivity()].merge(activity) }
        unattributedCapture.merge(other.unattributedCapture)
    }
}

public struct TimelineStretch: Equatable, Sendable {
    public let projectID: String
    /// Observed endpoints, equal for a lone moment. Estimates do not move them.
    public internal(set) var extent: Range<Date>
    public internal(set) var activity: TimelineActivity

    /// An empty stretch or query represents a moment at its lower bound.
    public func intersects(_ query: Range<Date>) -> Bool {
        if query.isEmpty { return extent.lowerBound == query.lowerBound || extent.contains(query.lowerBound) }
        return extent.isEmpty ? query.contains(extent.lowerBound) : extent.overlaps(query)
    }
}

public struct TimelineGap: Equatable, Sendable {
    public enum Presence: Equatable, Sendable {
        case unknown
        case awake(String)
        case gap(String)

        var stopsOwner: Bool {
            switch self {
            case .gap("Locked, asleep or paused"), .gap("Locked"): true
            default: false
            }
        }
    }

    /// Approximate log evidence. A change of label does not start a new break.
    public struct Segment: Equatable, Sendable {
        public let extent: Range<Date>
        public let presence: Presence
    }

    public let extent: Range<Date>
    public let segments: [Segment]
    public let absenceKnown: Bool
    public let estimatedOwnerMinutes: Int
    /// Join adjacent day fragments only when both meet at the same midnight.
    public func joins(_ next: Self) -> Bool { extent.upperBound == next.extent.lowerBound }
    public var presence: Presence { segments.count == 1 ? segments[0].presence : .unknown }
    public var reason: String {
        guard absenceKnown else { return "Unknown" }
        if estimatedOwnerMinutes > 0 { return "No session events · Includes estimated owner time" }
        return switch presence {
        case .unknown: "No session activity"
        case .awake(let label), .gap(let label): label
        }
    }
}

public struct TimelineDay: Equatable, Sendable {
    public struct LastActivity: Equatable, Sendable {
        public let recordID: String
        public let time: Date
        public let kind: ActivityKind
        public let lastOwnerPrompt: Date?
        public let lastAgentActivity: Date?
    }

    public struct Summary: Equatable, Sendable {
        public let sessions: Set<TimelineSession>
        public let ownerTurns: Int
        public let excludedPrompts: Int
        public let unknownKinds: [ActivityKind: Int]
        public let clippedAgentRecords: Int
        public let projectIDs: Set<String>
        public let sources: Set<SourceID>
        /// Actual session and capture events, excluding estimates and minute logs.
        public let activeWallClockMinutes: Int
        public let sessionWallClockMinutes: Int
        public let presenceMinutes: Int
        public let unattributedCaptureMinutes: Int
        public let estimatedOwnerWallClockMinutes: Int
        public let uncertainOwnerWallClockMinutes: Int
        /// Each estimated minute goes to the most recent prompt's project.
        public let estimatedOwnerProjectMinutes: Int
        public let uncertainOwnerProjectMinutes: Int
        public let ownerMinutesByOrigin: [StretchBuilder.PromptOrigin: Int]
        public let ownerMinutesByStartedFrom: [String?: Int]
        public let agentMinutesTouched: Int
        public var agentWallClockMinutes: Int { agentMinutesTouched }
        /// Sum of touched minutes. Concurrent project buckets can overlap.
        public let agentProjectMinutesTouched: Int
        public var agentProjectMinutes: Int { agentProjectMinutesTouched }
        /// Clock minutes touched in at least two buckets, including Other
        /// and Unattributed. Concurrent sessions in one bucket count once.
        public let parallelProjectAgentMinutes: Int
        public var parallelAgentMinutes: Int { parallelProjectAgentMinutes }
    }

    public let extent: Range<Date>
    /// Nil without an explicit snapshot or before the day starts.
    public let loadedExtent: Range<Date>?
    public let summary: Summary
    public let slices: [TimelineSlice]
    public let drawingSlices: [TimelineSlice]
    public let stretches: [TimelineStretch]
    public let gaps: [TimelineGap]
    public let presence: [TimelineGap.Segment]
    public let lastActivity: [String: LastActivity]
    public var leftOff: [String: LastActivity] { lastActivity }
}

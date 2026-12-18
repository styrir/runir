import Foundation

extension ActivityStore {
    /// Shared by live views and ingest, including when a later batch failed after a commit.
    package var dataVersion: Int64 {
        get throws { try reading { try $0.integer("PRAGMA data_version") } }
    }

    /// Only disclose folders on request and only for records still in
    /// this stretch's project. Several folders can contribute to one stretch.
    package func recordedFolders(for stretch: TimelineStretch) throws -> [String] {
        let ids = stretch.activity.records.values.flatMap { $0 }
        return try readingActivity {
            try $0.query("""
                SELECT DISTINCT working_folder FROM records
                WHERE id IN (SELECT value FROM json_each(?))
                  AND coalesce(project_id, 'unattributed') = ?
                  AND working_folder IS NOT NULL AND working_folder <> ''
                ORDER BY working_folder
                """, [Self.json(ids), .text(stretch.projectID)]) { $0.text(0) ?? "" }
        }
    }

    /// Recheck both choices under the writer lock. Forget or the resolver
    /// may have changed them since the owner opened the sheet.
    package func correct(_ stretch: TimelineStretch, folder: String, projectID: String) throws {
        try locked {
            guard projectID != stretch.projectID, projectID != "other", projectID != "unattributed",
                  try recordedFolders(for: stretch).contains(folder),
                  let project = try projects().first(where: { $0.id == projectID }) else {
                throw ActivityStoreError.invalidAttribution("activity or project changed")
            }
            try assignProject(project, toWorkingFolder: folder)
        }
    }

    /// A bounded metadata projection for the timeline. Never use these
    /// partial records for ingest or for displaying message content.
    public func timelineRecords(in range: Range<Date>) throws -> [ActivityRecord] {
        try readingActivity { try Self.timelineRecords(in: range, database: $0) }
    }

    static func timelineRecords(
        in range: Range<Date>, database: SQLiteConnection
    ) throws -> [ActivityRecord] {
        let start = range.lowerBound.milliseconds, end = range.upperBound.milliseconds
        guard start < end else { return [] }
        // Same column positions as record(_:), without text, titles or paths.
        let projection = """
            SELECT source, source_reference, session_id, kind, detail, start_ms, end_ms,
                   NULL, NULL, started_from, NULL, NULL, NULL, NULL, NULL, NULL, NULL,
                   project_id, project_confidence, NULL, id, project_rule,
                   NULL, NULL, prompt_origin, prompt_automated
            FROM records
            """
        // records_time covers the day plus a six-hour lookback. Earlier
        // overlaps can only be long spans. Keep the second predicate identical
        // to the partial index on (end_ms, start_ms) for those rare records.
        return try database.query("""
            \(projection)
            WHERE start_ms >= ?1 - 21600000 AND start_ms < ?2 AND (start_ms >= ?1 OR end_ms > ?1)
            UNION ALL
            \(projection)
            WHERE end_ms - start_ms > 21600000 AND start_ms < ?1 - 21600000 AND end_ms > ?1
            """, [.integer(start), .integer(end)], record)
    }
}

/// Keep reads and aggregation off the main actor. The persistent read-only
/// connection sees every commit as an external change, even from this store.
public actor TimelineCache {
    private let store: ActivityStore
    private let template: StretchBuilder
    private var revision: Int64?
    private var days: [TimelineDay] = []
    private var hidingCapture = false

    public init(
        store: ActivityStore, timeZone: TimeZone = .current,
        ownerWindowMinutes: Int = StretchBuilder.defaultOwnerWindowMinutes,
        pauseMinutes: Int = StretchBuilder.defaultPauseMinutes,
        promptOrigin: @escaping @Sendable (ActivityRecord) -> StretchBuilder.PromptOrigin = StretchBuilder.PromptOrigin.inferred
    ) {
        self.store = store
        template = StretchBuilder(timeZone: timeZone, ownerWindowMinutes: ownerWindowMinutes,
                                  pauseMinutes: pauseMinutes, promptOrigin: promptOrigin)
    }

    /// First sight of a project reserves a permanent slot. Only identity
    /// fingerprints go in the private store folder, never names or paths.
    package func colorSlots(for days: [TimelineDay]) throws -> [String: Int] {
        let folder = store.file.deletingLastPathComponent()
        let file = folder.appendingPathComponent("timeline-colors.json")
        let lock = try OpeningLock(folder: folder.path)
        defer { lock.release() }
        var order: [String]
        do {
            order = try JSONDecoder().decode([String].self, from: Data(contentsOf: file))
        } catch CocoaError.fileReadNoSuchFile {
            order = []
        }
        let count = order.count
        var indices = Dictionary(order.enumerated().map { ($1, $0) }, uniquingKeysWith: min)
        var slots: [String: Int] = [:]
        for day in days {
            for stretch in day.stretches {
                let id = stretch.projectID
                guard id != "other", id != "unattributed", slots[id] == nil else { continue }
                let key = projectDigest(id)
                if indices[key] == nil {
                    indices[key] = order.count
                    order.append(key)
                }
                slots[id] = indices[key]
            }
        }
        if order.count != count {
            try JSONEncoder().encode(order).write(to: file, options: .atomic)
        }
        return slots
    }

    public func invalidate(_ range: Range<Date>? = nil) {
        guard let range else { days.removeAll(); return }
        days.removeAll { range.isEmpty ? $0.extent.contains(range.lowerBound) : $0.extent.overlaps(range) }
    }

    public func day(containing date: Date, asOf: Date = .now) throws -> TimelineDay {
        let (current, hidden) = try store.readingActivity { (try $0.integer("PRAGMA data_version"), $0.hidingCapture) }
        if revision != current || hidden != hidingCapture {
            hidingCapture = hidden
            days.removeAll()
            revision = current
        }
        let cutoff = min(asOf, .now)
        let interval = template.calendar.dateInterval(of: .day, for: date)!
        if interval.end <= cutoff, let i = days.firstIndex(where: { $0.extent.contains(date) }) {
            let cached = days.remove(at: i)
            days.append(cached)
            return cached
        }
        let range = interval.start..<interval.end
        var builder = template
        try builder.replace(range: range, with: store.timelineRecords(in: range))
        let result = builder.day(containing: date, asOf: cutoff)
        if interval.end <= cutoff {
            // Retain at most a month of completed days, most recently used last.
            if days.count == 31 { days.removeFirst() }
            days.append(result)
        }
        return result
    }
}

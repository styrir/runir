import Foundation
import CSQLite

/// What a search went through. Says nothing about what happened: only what
/// there was to find.
public struct SearchCoverage: Equatable, Sendable {
    public struct Source: Equatable, Sendable {
        public let source: SourceID
        /// Records that match the filter and have words to find.
        public let searched: Int
        /// Messages and captures that match it but hold no words, because none
        /// could be kept. Agents' steps and minute logs never have any and are not counted.
        public let withoutWords: Int
        /// From the first to the last thing recorded from this source, whatever the filter.
        public let recordedMs: Range<Int64>
    }
    /// Every source that has records, by name, also those the filter leaves out. A record that names T3 Code is
    /// counted there and not again under its own source, whose times still include it.
    public let sources: [Source]
    /// The owner has used Forget. When, or on what, is not kept.
    public let hasForgotten: Bool
}

extension ActivityStore {
    /// Looks at every record once, so call it off the main thread. Throws
    /// `CancellationError` soon after `isCancelled` becomes true.
    public func searchCoverage(
        matching filter: ActivityFilter = ActivityFilter(), isCancelled: () -> Bool = { false }
    ) throws -> SearchCoverage {
        let (condition, values) = filter.sql
        // `octet_length` tells whether there is text without reading it. SQLite
        // has it since 3.43, which the first versions of macOS 14 may lack.
        let hasText = sqlite3_libversion_number() >= 3_043_000 ? "octet_length(text) > 0" : "text <> ''"
        let hasWords = "(\(hasText) OR ifnull(window_title, '') <> '' OR ifnull(address, '') <> '')"
        let kinds = "kind NOT IN ('\(ActivityKind.toolCall.rawValue)', '\(ActivityKind.subagentWork.rawValue)', "
            + "'\(ActivityKind.presence.rawValue)', '\(ActivityKind.gap.rawValue)')"
        return try searchingActivity { database in try database.stoppable(isCancelled) {
            let found = try database.query("""
                SELECT source, isT3, min(start_ms), max(end_ms), sum(matches AND words), sum(matches AND NOT words AND message)
                FROM (SELECT source, start_ms, end_ms, (\(condition)) AS matches, ifnull(\(SourceID.isT3Code()), 0) AS isT3, \(hasWords) AS words, \(kinds) AS message FROM records)
                GROUP BY source, isT3
                """, values) {
                (isT3: $0.integer(1) == 1, SearchCoverage.Source(
                    source: SourceID(rawValue: $0.text(0) ?? ""), searched: Int($0.integer(4) ?? 0), withoutWords: Int($0.integer(5) ?? 0),
                    recordedMs: ($0.integer(2) ?? 0)..<($0.integer(3) ?? 0)))
            }
            var named: [SourceID: SearchCoverage.Source] = [:]
            func add(_ part: SearchCoverage.Source, to name: SourceID, counted: Bool) {
                let old = named[name], time = part.recordedMs, before = old?.recordedMs ?? time
                named[name] = SearchCoverage.Source(
                    source: name, searched: (old?.searched ?? 0) + (counted ? part.searched : 0),
                    withoutWords: (old?.withoutWords ?? 0) + (counted ? part.withoutWords : 0),
                    recordedMs: min(before.lowerBound, time.lowerBound)..<max(before.upperBound, time.upperBound))
            }
            for (isT3, part) in found {
                add(part, to: part.source, counted: !isT3)
                if isT3 { add(part, to: .t3Code, counted: true) }
            }
            let sources = named.values.sorted { $0.source.rawValue < $1.source.rawValue }
            return SearchCoverage(sources: sources, hasForgotten: try database.integer("SELECT EXISTS(SELECT 1 FROM forgotten)") == 1)
        } }
    }

    /// What there is to filter by: the sources that have records, and T3 Code if any of those name it.
    public func sourceChoices() throws -> [SourceID] {
        let named = try readingActivity { try $0.integer("SELECT EXISTS(SELECT 1 FROM records WHERE \(SourceID.isT3Code()))") == 1 }
        return try recordedSources() + (named ? [.t3Code] : [])
    }

    /// The names of the sources that have records. Skips from one to the next
    /// in the index instead of reading them all.
    public func recordedSources() throws -> [SourceID] {
        try readingActivity {
            try $0.query("""
                WITH RECURSIVE found(name) AS (
                    SELECT min(source) FROM records
                    UNION ALL SELECT (SELECT min(source) FROM records WHERE source > name) FROM found WHERE name IS NOT NULL)
                SELECT name FROM found WHERE name IS NOT NULL
                """) { SourceID(rawValue: $0.text(0) ?? "") }
        }
    }
}

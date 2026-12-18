import Foundation

/// Text with the words that matched marked in it.
public struct MarkedText: Equatable, Sendable {
    public struct Run: Equatable, Sendable {
        public let text: String
        public let isMatch: Bool
        init(_ text: String, _ isMatch: Bool) { self.text = text; self.isMatch = isMatch }
    }
    public let runs: [Run]
    public var plain: String { runs.map(\.text).joined() }
    /// Just the marked parts.
    public var matched: [String] { runs.filter(\.isMatch).map(\.text) }

    init(runs: [Run]) { self.runs = runs }
    public init(plain: String) { runs = [Run(Self.displayable(plain), false)] }

    /// Control characters, a zero byte among them, have no shape of their own
    /// and cut a text short in places that take them for its end. Each is shown
    /// as a space. Tabs and line breaks stay.
    private static func displayable(_ text: String) -> String {
        func isControl(_ scalar: Unicode.Scalar) -> Bool {
            scalar.properties.generalCategory == .control && scalar != "\t" && scalar != "\n" && scalar != "\r"
        }
        guard text.unicodeScalars.contains(where: isControl) else { return text }
        return String(String.UnicodeScalarView(text.unicodeScalars.map { isControl($0) ? " " : $0 }))
    }

    /// Marks the terms without SQLite's help, for what that cannot mark: symbols,
    /// and texts with a zero byte, where it leaves out all up to the next match.
    init(_ text: String, marking terms: [SearchTerm], asBeginnings: Bool) {
        let text = Self.displayable(text) as NSString
        let ranges = terms.flatMap { $0.marks(in: text, asBeginning: asBeginnings && $0.canBeABeginning) }.sorted { $0.location < $1.location }
        var runs: [Run] = []
        var place = 0
        for range in ranges where range.upperBound > place {
            let start = max(range.location, place)
            if start > place { runs.append(Run(text.substring(with: NSRange(location: place, length: start - place)), false)) }
            runs.append(Run(text.substring(with: NSRange(location: start, length: range.upperBound - start)), true))
            place = range.upperBound
        }
        if place < text.length { runs.append(Run(text.substring(from: place), false)) }
        self.runs = runs
    }

    /// Code points that Unicode sets aside for a program's own use, so no
    /// proper text contains them. If some does, no more than its marks are off.
    private static let opening = Unicode.Scalar(0xFDD0 as UInt32)!, closing = Unicode.Scalar(0xFDD1 as UInt32)!
    /// The two as arguments in SQL.
    static let marks = "'\(opening)', '\(closing)'"

    /// Takes apart what SQLite returned with those two around each match.
    init(marked: String) {
        var runs: [Run] = []
        var isMatch = false
        var run = String.UnicodeScalarView()
        func end() {
            if !run.isEmpty { runs.append(Run(Self.displayable(String(run)), isMatch)) }
            run = String.UnicodeScalarView()
        }
        for scalar in marked.unicodeScalars {
            switch scalar {
            case Self.opening: end(); isMatch = true
            case Self.closing: end(); isMatch = false
            default: run.append(scalar)
            }
        }
        end()
        self.runs = runs
    }
}

extension MarkedText {
    /// At most `length` characters, from a little before the first match, with
    /// an ellipsis wherever something was left out.
    public func cut(to length: Int) -> (text: MarkedText, isWhole: Bool) {
        let total = runs.reduce(0) { $0 + $1.text.count }
        guard total > length else { return (self, true) }
        let before = runs.prefix { !$0.isMatch }.reduce(0) { $0 + $1.text.count }
        let start = before == total ? 0 : max(0, min(before - length / 4, total - length))
        var position = 0
        var kept: [Run] = start > 0 ? [Run("…", false)] : []
        for run in runs {
            let count = run.text.count
            let from = max(0, start - position), until = min(count, start + length - position)
            if from < until { kept.append(Run(String(run.text.dropFirst(from).prefix(until - from)), run.isMatch)) }
            position += count
        }
        if start + length < total { kept.append(Run("…", false)) }
        return (MarkedText(runs: kept), false)
    }

    /// Without line breaks, for a list.
    public var oneLine: MarkedText {
        MarkedText(runs: runs.map { run in
            let parts = run.text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
            return Run(parts.enumerated().filter { $0.offset == 0 || $0.offset == parts.count - 1 || !$0.element.isEmpty }
                .map(\.element).joined(separator: " "), run.isMatch)
        })
    }

    /// The text in pieces of at most `length` characters, so that a long one can be drawn a piece at a time: drawing
    /// takes as long as the text is long. It is divided at the end of a line, which then is left out, or else after a
    /// space, or where it must be.
    public func pieces(atMost length: Int) -> [MarkedText] {
        let text = runs.reduce(into: "") { $0 += $1.text }
        var starts: [String.Index] = [], ends: [String.Index] = []
        var start = text.startIndex
        while start < text.endIndex {
            var end = text.index(start, offsetBy: length, limitedBy: text.endIndex) ?? text.endIndex
            var next = end
            if end < text.endIndex {
                let part = text[start...end]
                if let line = part.lastIndex(where: \.isNewline), line > start { (end, next) = (line, text.index(after: line)) }
                else if let space = part.dropLast().lastIndex(of: " ") { end = text.index(after: space); next = end }
            }
            starts.append(start)
            ends.append(end)
            start = next
        }
        var pieces: [[Run]] = Array(repeating: [], count: starts.count)
        // The marks again, over the pieces.
        var from = text.startIndex, index = 0
        for run in runs {
            let until = text.utf8.index(from, offsetBy: run.text.utf8.count)
            while index < starts.count, ends[index] <= from { index += 1 }
            var piece = index
            while piece < starts.count, starts[piece] < until {
                let low = max(from, starts[piece]), high = min(until, ends[piece])
                if low < high { pieces[piece].append(Run(String(text[low..<high]), run.isMatch)) }
                piece += 1
            }
            from = until
        }
        return pieces.map(MarkedText.init(runs:))
    }
}

/// What a screen shows of one record.
public struct RecollectionItem: Identifiable, Equatable, Sendable {
    public enum Place: CaseIterable, Sendable { case title, address, text }

    public let id: String
    let reference: String
    public let source: SourceID
    /// `.t3Code` if the record names it, else the source.
    public let shownAs: SourceID
    public let kind: ActivityKind
    public let startMs: Int64
    public let appName: String?
    public let title: MarkedText?
    public let address: MarkedText?
    /// In a list, the part that matched, or the beginning. Empty if the record has no text.
    public let text: MarkedText
    /// Nil until the resolver has looked at it.
    public let project: ProjectAttribution?
    public let projectName: String?

    /// Everywhere a word was found.
    public var places: [Place] {
        Place.allCases.filter { place in
            switch place {
            case .title: title?.matched.isEmpty == false
            case .address: address?.matched.isEmpty == false
            case .text: !text.matched.isEmpty
            }
        }
    }
    public var start: Date { Date(timeIntervalSince1970: Double(startMs) / 1000) }
}

/// One search result, with what is needed to say why it was found.
public struct RecollectionMatch: Identifiable, Equatable, Sendable {
    /// How closely the words match, the closest first. This is the first thing
    /// results are ordered by; the second is time, newest first.
    public enum Precision: Int, CaseIterable, Sendable {
        /// The words stand side by side, in the order given. A single word is always `words`.
        case phrase
        /// Every word is there as it was typed.
        case words
        /// Every word is there, but not with the symbols it was typed with.
        case wordsWithoutSymbols
        /// Some word is only the beginning of one that is there.
        case beginnings
    }
    public let item: RecollectionItem
    public let precision: Precision
    public var id: String { item.id }
}

/// A record and what happened around it.
public struct RecollectionMoment: Equatable, Sendable {
    /// With its whole text.
    public let item: RecollectionItem
    /// A quarter of an hour on either side of when it began. Milliseconds since 1970.
    public let range: Range<Int64>
    /// What happened in that time, oldest first, with the moment itself in its
    /// place. Agents' steps and the capture agent's minute log are left out.
    public let nearby: [RecollectionItem]
    /// How many more there are, when only the nearest in time are given.
    public let omitted: Int
    /// Tool calls and delegated work in that time.
    public let agentSteps: Int
}

public struct RecollectionResults: Equatable, Sendable {
    public let matches: [RecollectionMatch]
    /// More records match than were asked for.
    public let hasMore: Bool
    /// What was typed but has no letter or digit, and so could not be looked for.
    public var leftOut: [String] = []
}

extension ActivityStore {
    /// Records that hold every word of `words` in their text, window title or
    /// address: the closest matches first (see `RecollectionMatch.Precision`),
    /// and the newest first among equals. The words are taken literally; case
    /// and accents are ignored. Throws `CancellationError` soon after
    /// `isCancelled` becomes true, also when that was while it waited its turn.
    public func recollect(_ words: String, matching filter: ActivityFilter = ActivityFilter(), limit: Int = 50, isCancelled: () -> Bool = { false }) throws -> RecollectionResults {
        let (terms, leftOut) = Self.searchTerms(words)
        guard !terms.isEmpty, limit > 0 else { return RecollectionResults(matches: [], hasMore: false, leftOut: leftOut) }
        return try searchingActivity { database in try database.stoppable(isCancelled) {
            var found: [(row: Int64, precision: RecollectionMatch.Precision)] = []
            var seen: Set<Int64> = []
            for precision in RecollectionMatch.Precision.allCases where found.count <= limit {
                guard let query = Query(terms, precision) else { continue }
                for row in try Self.newestRows(matching: query, filter, limit: limit + 1 + found.count, in: database) where seen.insert(row).inserted {
                    found.append((row, precision))
                }
            }
            let shown = found.prefix(limit)
            var matches: [Int64: RecollectionMatch] = [:]
            for (precision, hits) in Dictionary(grouping: shown, by: \.precision) {
                guard let query = Query(terms, precision) else { continue }
                try matches.merge(Self.matches(hits.map(\.row), query, in: database)) { first, _ in first }
            }
            // A record deleted since it was found is left out.
            return RecollectionResults(matches: shown.compactMap { matches[$0.row] }, hasMore: found.count > limit, leftOut: leftOut)
        } }
    }

    /// Whether any word has a letter or digit. The index holds nothing else.
    public static func canSearch(_ words: String) -> Bool { !searchTerms(words).terms.isEmpty }

    /// The typed words that can be looked for, and those without a letter or digit, which cannot.
    static func searchTerms(_ words: String) -> (terms: [SearchTerm], leftOut: [String]) {
        let typed = words.unicodeScalars.split { $0.properties.isWhitespace || $0.value == 0 }.map { String(String.UnicodeScalarView($0)) }
        let all = zip(typed, literalTerms(words)).map(SearchTerm.init)
        return (all.filter { !$0.tokens.isEmpty }, all.filter { $0.tokens.isEmpty }.map(\.typed))
    }

    /// What to ask for at one degree of precision. Nil if it would find nothing
    /// that a closer one does not.
    private struct Query {
        let terms: [SearchTerm]
        let precision: RecollectionMatch.Precision
        let index: String
        /// Terms that must also stand in the text as they were typed.
        let literals: [SearchTerm]

        init?(_ terms: [SearchTerm], _ precision: RecollectionMatch.Precision) {
            self.terms = terms
            self.precision = precision
            let plain = terms.map(\.quoted).joined(separator: " ")
            switch precision {
            case .phrase:
                guard terms.count > 1 else { return nil }
                index = terms.map(\.quoted).joined(separator: " + ")
                literals = terms.filter(\.hasSymbols)
            case .words:
                index = plain
                literals = terms.filter(\.hasSymbols)
            case .wordsWithoutSymbols:
                guard terms.contains(where: { $0.hasSymbols && !$0.needsItsSymbols }) else { return nil }
                index = plain
                literals = terms.filter(\.needsItsSymbols)
            case .beginnings:
                guard terms.contains(where: \.canBeABeginning) else { return nil }
                index = terms.map { $0.canBeABeginning ? $0.quoted + " *" : $0.quoted }.joined(separator: " ")
                literals = terms.filter(\.needsItsSymbols)
            }
        }

        func mark(_ text: String) -> MarkedText { MarkedText(text, marking: terms, asBeginnings: precision == .beginnings) }
    }

    /// The text index knows nothing of time, and reading the time of each match
    /// from its record means reading most of the store when the word is common.
    /// So this walks the time index, newest first, and keeps what the text
    /// index found, until there are enough.
    private static func newestRows(matching query: Query, _ filter: ActivityFilter, limit: Int, in database: SQLiteConnection) throws -> [Int64] {
        let (condition, values) = filter.sql
        // The text is read last, and only of what the index found.
        let literals = query.literals.map { _ in " AND runir_holds(?, text, window_title, address)" }.joined()
        let isFound = "+row IN (SELECT rowid FROM records_fts WHERE records_fts MATCH ?) AND \(condition)"
        return try database.query("""
            SELECT row FROM records \(database.hidingCapture ? "" : "INDEXED BY records_time")
            WHERE \(literals.isEmpty ? isFound : "CASE WHEN \(isFound) THEN 1\(literals) ELSE 0 END")
            ORDER BY start_ms DESC, row DESC LIMIT ?
            """, [.text(query.index)] + values + query.literals.map { .text($0.typed) } + [.integer(Int64(limit))]) { $0.integer(0) ?? 0 }
    }

    /// Goes through everything the query finds once, instead of looking each
    /// row up: SQLite would work the whole query out again for every row, which
    /// for the beginning of a common word takes far longer. The plus sign says so.
    private static func matches(_ rows: [Int64], _ query: Query, in database: SQLiteConnection) throws -> [(Int64, RecollectionMatch)] {
        let marks = MarkedText.marks
        return try database.query("""
            SELECT \(itemColumns),
                   highlight(records_fts, 1, \(marks)), highlight(records_fts, 2, \(marks)), snippet(records_fts, 0, \(marks), '…', 40), r.row, \(unmarked(query))
            FROM records_fts f CROSS JOIN records r ON r.row=f.rowid LEFT JOIN projects p ON p.id=r.project_id
            WHERE records_fts MATCH ? AND +f.rowid IN (SELECT value FROM json_each(?))
            """, [.text(query.index), .text("[" + rows.map(String.init).joined(separator: ",") + "]")]) {
            ($0.integer(14) ?? 0, RecollectionMatch(item: item($0, query, unmarkedFrom: 15, textUpTo: excerptLength), precision: query.precision))
        }
    }

    /// A word can be as long as a record, so counting words is not enough.
    private static let excerptLength = 400

    /// The title, address and text as they are, or null where SQLite's marking will do.
    private static func unmarked(_ query: Query) -> String {
        ["r.window_title", "r.address", "r.text"].map {
            query.terms.contains(where: \.hasSymbols) ? $0 : "CASE WHEN instr(\($0), char(0)) > 0 THEN \($0) END"
        }.joined(separator: ", ")
    }

    // MARK: The moment

    /// The record with this id, with the words that led to it marked if they
    /// are in it, and what happened around it. Nil if it is no longer there.
    public func moment(_ id: String, words: String) throws -> RecollectionMoment? {
        let terms = Self.searchTerms(words).terms
        return try searchingActivity { database in
            let marked: RecollectionItem? = try terms.isEmpty ? nil : {
                let marks = MarkedText.marks
                for precision in [RecollectionMatch.Precision.words, .wordsWithoutSymbols, .beginnings] {
                    guard let query = Query(terms, precision) else { continue }
                    let literals = query.literals.map { _ in " AND runir_holds(?, r.text, r.window_title, r.address)" }.joined()
                    let found = try database.query("""
                        SELECT \(Self.itemColumns), highlight(records_fts, 1, \(marks)), highlight(records_fts, 2, \(marks)), highlight(records_fts, 0, \(marks)),
                               \(Self.unmarked(query))
                        FROM records r CROSS JOIN records_fts f ON f.rowid=r.row LEFT JOIN projects p ON p.id=r.project_id
                        WHERE r.id=? AND records_fts MATCH ?\(literals)
                        """, [.text(id), .text(query.index)] + query.literals.map { .text($0.typed) }) { Self.item($0, query, unmarkedFrom: 14) }
                    if let item = found.first { return item }
                }
                return nil
            }()
            let plain = "SELECT \(Self.itemColumns), r.window_title, r.address"
            let from = "FROM records r LEFT JOIN projects p ON p.id=r.project_id WHERE"
            guard let item = try marked ?? database.query("\(plain), r.text \(from) r.id=?", [.text(id)], { Self.item($0) }).first else { return nil }
            let range = item.startMs - Self.aroundMoment..<item.startMs + Self.aroundMoment
            let (overlap, times) = Self.overlapping(range)
            let steps = "kind IN ('\(ActivityKind.toolCall.rawValue)', '\(ActivityKind.subagentWork.rawValue)')"
            let shown = "kind NOT IN ('\(ActivityKind.toolCall.rawValue)', '\(ActivityKind.subagentWork.rawValue)', "
                + "'\(ActivityKind.presence.rawValue)', '\(ActivityKind.gap.rawValue)')"
            let counts = try database.query(
                "SELECT total(\(steps)), total(\(shown)) FROM records WHERE \(overlap)", times) { (Int($0.real(0) ?? 0), Int($0.real(1) ?? 0)) }
            // By bytes, since substr() takes a zero byte for the end of a text.
            let nearby = try database.query("""
                \(plain), substr(CAST(r.text AS BLOB), 1, 1200) \(from) \(overlap) AND \(shown)
                ORDER BY r.id<>?, abs(r.start_ms-?), r.id LIMIT 200
                """, times + [.text(id), .integer(item.startMs)]) { Self.item($0, textUpTo: 300) }
            return RecollectionMoment(
                item: item, range: range, nearby: nearby.sorted { ($0.startMs, $0.id) < ($1.startMs, $1.id) },
                omitted: max(0, (counts.first?.1 ?? 0) - nearby.count), agentSteps: counts.first?.0 ?? 0)
        }
    }

    private static let aroundMoment: Int64 = 15 * 60_000

    /// Title, address and text follow, marked or not, as columns 11, 12 and 13.
    private static let itemColumns = """
        r.id, r.source_reference, r.source, r.kind, r.start_ms, r.app_name, r.project_id, r.project_confidence, r.project_rule, p.name, r.started_from
        """

    /// With a query, the three are marked by SQLite, except those that follow
    /// as they are from column `unmarkedFrom`. Without one nothing is marked.
    private static func item(_ row: SQLiteRow, _ query: Query? = nil, unmarkedFrom: Int32 = 0, textUpTo length: Int? = nil) -> RecollectionItem {
        func words(_ index: Int32) -> MarkedText? {
            guard let text = row.text(11 + index), !text.isEmpty || query != nil else { return nil }
            guard let query else { return MarkedText(plain: text) }
            if let unmarked = row.text(unmarkedFrom + index) { return unmarked.isEmpty ? nil : query.mark(unmarked) }
            return text.isEmpty ? nil : MarkedText(marked: text)
        }
        let text = words(2) ?? MarkedText(runs: [])
        let source = SourceID(rawValue: row.text(2) ?? "")
        return RecollectionItem(
            id: row.text(0) ?? "", reference: row.text(1) ?? "", source: source, shownAs: source.shown(startedFrom: row.text(10)),
            kind: ActivityKind(rawValue: row.text(3) ?? ""), startMs: row.integer(4) ?? 0, appName: row.text(5),
            title: words(0), address: words(1), text: length.map { text.cut(to: $0).text } ?? text,
            project: row.text(6).flatMap { id in
                row.real(7).map { ProjectAttribution(projectID: id, confidence: $0, rule: row.text(8).flatMap(ProjectResolver.Rule.init)) }
            },
            projectName: row.text(9))
    }
}

/// As with records, printing or dumping any of these must not put recorded
/// text in a log.
extension MarkedText: CustomStringConvertible, CustomReflectable {
    public var description: String { "MarkedText(\(runs.count) parts)" }
    public var customMirror: Mirror { Mirror(self, children: ["parts": runs.count], displayStyle: .struct) }
}
extension RecollectionItem: CustomStringConvertible, CustomReflectable {
    public var description: String { "RecollectionItem(\(source.rawValue) \(kind.rawValue) \(id.prefix(12)))" }
    public var customMirror: Mirror {
        Mirror(self, children: ["id": id, "source": source.rawValue, "kind": kind.rawValue], displayStyle: .struct)
    }
}

import Foundation
import MinniCore
import RunirSources

/// What is known of the capture agent's rules.
enum CaptureKnowledge: Sendable {
    /// This build does not read the capture agent's data.
    case notRead
    case unreadable
    case rules(MinniConfig)
}

/// What the screen says when a search finds nothing: what was searched, and
/// what could be missing from it. Every line comes from the store, the minute
/// log or the settings. None says that the thing did not happen.
struct RecollectionMiss: Equatable {
    /// One sentence: how much was searched, from where, when and for what.
    let searched: String
    /// What was not searched, or cannot be.
    let limits: [String]
    /// When the capture agent's own log says that nothing could be captured, and why.
    let captureGaps: [String]
    /// When no agent session recorded anything, so there are no words from one.
    let quietTimes: [String]
    /// Said in place of both when the time is too long to list them.
    let gapNote: String?
    /// The capture rules that could have kept it out, those the words name first.
    let rules: [String]
    /// The same words are found once the filters are taken away.
    let foundOutsideFilters: Bool

    /// The longest time gaps are listed for. Every day of it has to be read.
    static let maximumDays = 31
    private static let shown = 6
    private static let shortestQuietTime: TimeInterval = 30 * 60

    /// `days` are those of the time searched, or nil if there are more than `maximumDays`.
    init(words: String, filters: RecollectionFilters, projectName: String? = nil, coverage: SearchCoverage, days: [TimelineDay]?,
         capture: CaptureKnowledge, reading: String?, problem: String? = nil, leftOut: [String] = [], foundOutsideFilters: Bool, now: Date = .now, calendar: Calendar = .current) {
        let clock = RecollectionClock(calendar: calendar, now: now)
        let range = filters.time.range(now: now, calendar: calendar)
        self.foundOutsideFilters = foundOutsideFilters
        searched = Self.searched(words, filters, projectName, coverage, range, clock)

        // What could not be searched.
        var limits: [String] = []
        if let reading { limits.append("Rúnir is still reading, so more may turn up: \(reading).") }
        if let problem { limits.append("The last update had problems, so something may be missing: \(problem).") }
        if let note = Self.note(leftOut: leftOut) { limits.append(note) }
        if Self.hasUnspacedWriting(words) {
            limits.append("Text written without spaces between words, such as Chinese, Japanese or Thai, is found only by how a stretch of it begins. A word further in can’t be found.")
        }
        var isRead = true
        if case .notRead = capture { isRead = false }
        if let note = Self.captureNote(filters, isRead: isRead, isStored: coverage.sources.contains { $0.source == "capture" }, past: true) {
            limits.append(note)
        }
        if filters.includesCapture, case .unreadable = capture {
            limits.append("The capture settings couldn’t be read, so the rules that apply are unknown.")
        }
        if let range {
            for source in coverage.sources where filters.source == nil || filters.source == source.source {
                guard source.source == "capture" ? filters.includesCapture : filters.includesSessions else { continue }
                let first = Date(timeIntervalSince1970: Double(source.recordedMs.lowerBound) / 1000)
                let last = Date(timeIntervalSince1970: Double(source.recordedMs.upperBound) / 1000)
                if last < range.lowerBound || first >= range.upperBound {
                    limits.append("Nothing from \(source.source.title) is stored for this time. "
                        + "What there is runs from \(clock.day(first)) to \(clock.day(last)).")
                }
            }
        }
        let silent = coverage.sources.reduce(0) { $0 + $1.withoutWords }
        if silent > 0 {
            limits.append(silent == 1 ? "1 message or capture from this time holds no searchable words."
                : "\(clock.number(silent)) messages or captures from this time hold no searchable words.")
        }
        if filters.includesSessions { limits.append("Agents’ tool output, attached files and tasks handed to other agents are never searchable.") }
        if coverage.hasForgotten { limits.append("You have used Forget. What was removed can’t be found, and Rúnir keeps no note of what it was.") }
        self.limits = limits

        // Gaps, from the days the timeline shows.
        var blocked: [(extent: Range<Date>, reason: String)] = [], quiet: [(extent: Range<Date>, reason: String)] = []
        for day in days ?? [] {
            if filters.includesCapture {
                for segment in day.presence {
                    if case .gap(let reason) = segment.presence { Self.add(segment.extent, reason, to: &blocked) }
                }
            }
            if filters.includesSessions {
                for gap in day.gaps where gap.absenceKnown { Self.add(gap.extent, "", to: &quiet) }
            }
        }
        quiet.removeAll { $0.extent.upperBound.timeIntervalSince($0.extent.lowerBound) < Self.shortestQuietTime }
        captureGaps = Self.lines(blocked, clock)
        quietTimes = Self.lines(quiet, clock)
        gapNote = days == nil ? "Gaps aren’t listed for more than \(Self.maximumDays) days at once. Choose a shorter time to see them." : nil

        if filters.includesCapture, case .rules(let config) = capture {
            rules = Self.rules(config, words, until: range?.upperBound ?? now, clock)
        } else {
            rules = []
        }
    }

    /// What has to be said of screen capture, from what the store holds and
    /// whether more is being read. Nil when it is covered like the rest.
    static func captureNote(_ filters: RecollectionFilters, isRead: Bool, isStored: Bool, past: Bool = false) -> String? {
        guard filters.includesCapture else { return isRead || isStored ? "Screen capture was left out by your filters." : nil }
        if isRead { return nil }
        return isStored
            ? "Screen capture isn’t being read now. What was read before \(past ? "was" : "is") searched, but anything you only saw or copied since then can’t be found here."
            : "Screen capture isn’t being read, so anything you only saw on screen or copied can’t be found here."
    }

    static func note(leftOut: [String]) -> String? {
        guard let last = leftOut.last else { return nil }
        let names = leftOut.count == 1 ? "“\(last)” was" : leftOut.dropLast().map { "“\($0)”" }.joined(separator: ", ") + " and “\(last)” were"
        return names + " left out: symbols on their own can’t be searched."
    }

    /// Chinese, Japanese, Thai, Lao, Burmese and Khmer. The index takes such
    /// text for one long word up to the next space or punctuation.
    private static func hasUnspacedWriting(_ words: String) -> Bool {
        let blocks: [ClosedRange<UInt32>] = [
            asUnspaced("\u{0E00}", "\u{0EFF}"), asUnspaced("\u{1000}", "\u{109F}"), asUnspaced("\u{1780}", "\u{17FF}"),
            asUnspaced("\u{3040}", "\u{30FF}"), asUnspaced("\u{3400}", "\u{9FFF}"), asUnspaced("\u{F900}", "\u{FAFF}"), asUnspaced("\u{20000}", "\u{3FFFD}")
        ]
        return words.unicodeScalars.contains { scalar in blocks.contains { $0.contains(scalar.value) } }
    }
    private static func asUnspaced(_ first: Unicode.Scalar, _ last: Unicode.Scalar) -> ClosedRange<UInt32> { first.value...last.value }

    private static func searched(_ words: String, _ filters: RecollectionFilters, _ projectName: String?, _ coverage: SearchCoverage,
                                 _ range: Range<Date>?, _ clock: RecollectionClock) -> String {
        let sources = coverage.sources.filter { $0.searched > 0 }.sorted { ($1.searched, $0.source.rawValue) < ($0.searched, $1.source.rawValue) }
        let amounts = sources.enumerated().map { index, source in
            clock.number(source.searched) + (index == 0 ? (source.searched == 1 ? " item" : " items") : "") + " from " + source.source.title
        }
        let what = amounts.count > 1 ? amounts.dropLast().joined(separator: ", ") + " and " + amounts.last! : amounts.first
        var parts = [what.map { "Searched " + $0 } ?? "There was nothing to search"]
        parts.append(range.map(clock.days) ?? "any time")
        if let kind = filters.kind { parts.append("only \(kind.pluralTitle)") }
        if filters.project == .unattributed { parts.append("only without a project") }
        if let projectName { parts.append("only project \(projectName)") }
        return parts.joined(separator: ", ") + ", for “\(words)”."
    }

    /// Joins what continues, such as a night that crosses midnight.
    private static func add(_ extent: Range<Date>, _ reason: String, to spans: inout [(extent: Range<Date>, reason: String)]) {
        if let last = spans.last, last.reason == reason, last.extent.upperBound == extent.lowerBound {
            spans[spans.count - 1].extent = last.extent.lowerBound..<extent.upperBound
        } else {
            spans.append((extent, reason))
        }
    }

    /// The longest few in order of time, and how many more there are.
    private static func lines(_ spans: [(extent: Range<Date>, reason: String)], _ clock: RecollectionClock) -> [String] {
        func length(_ extent: Range<Date>) -> TimeInterval { extent.upperBound.timeIntervalSince(extent.lowerBound) }
        let longest = spans.sorted { length($0.extent) > length($1.extent) }.prefix(shown).sorted { $0.extent.lowerBound < $1.extent.lowerBound }
        let lines = longest.map { clock.span($0.extent) + ($0.reason.isEmpty ? "" : " · " + $0.reason) }
        return lines + (spans.count > shown ? ["and \(clock.number(spans.count - shown)) shorter"] : [])
    }

    private static func rules(_ config: MinniConfig, _ words: String, until end: Date, _ clock: RecollectionClock) -> [String] {
        let terms = words.lowercased().split(whereSeparator: \.isWhitespace).filter { $0.count > 2 }
        func isNamed(_ name: String) -> Bool { terms.contains { name.lowercased().contains($0) } }
        /// Those the words name first, then by name, and no more than a few.
        func few(_ names: [String]) -> (shown: [String], more: Int) {
            let sorted = names.sorted { (isNamed($0) ? 0 : 1, $0.lowercased()) < (isNamed($1) ? 0 : 1, $1.lowercased()) }
            return (Array(sorted.prefix(shown)), max(0, sorted.count - shown))
        }
        var lines = AppsList.lockedNames.filter(isNamed).map { "\($0): always blocked" }
        let denied = (config.appDecisions ?? [:]).values.filter { $0.decision == .deny && $0.decidedAt < end.milliseconds }
        let since = Dictionary(denied.map { ($0.name, $0.decidedAt) }, uniquingKeysWith: min)
        let apps = few(Array(since.keys))
        lines += apps.shown.map { name in
            let decided = since[name] ?? 0
            return "\(name): not allowed" + (decided > 0 ? " since " + clock.moment(Date(timeIntervalSince1970: Double(decided) / 1000)) : "")
        }
        if apps.more > 0 { lines.append("and \(apps.more) more apps that are not allowed") }
        let sites = few(Array(Set(config.excludedDomains.map(BlockedSitesSection.bare))))
        if !sites.shown.isEmpty {
            lines.append("Blocked websites: " + sites.shown.joined(separator: ", ") + (sites.more > 0 ? " and \(sites.more) more" : ""))
        }
        if config.appDecisions != nil { lines.append("Apps without a choice are not captured until you allow them.") }
        lines.append("Password managers, Obsidian and apps excluded in the capture settings are never captured.")
        lines.append("Private windows, protected folders, password fields and pages whose address can’t be read are never captured.")
        return lines
    }
}

/// Times as the results and the explanation write them.
struct RecollectionClock {
    var calendar: Calendar = .current
    var now: Date = .now

    private var style: Date.FormatStyle {
        Date.FormatStyle(locale: calendar.locale ?? .current, calendar: calendar, timeZone: calendar.timeZone)
    }
    func day(_ date: Date) -> String {
        let style = style.day().month(.abbreviated)
        return date.formatted(calendar.isDate(date, equalTo: now, toGranularity: .year) ? style : style.year())
    }
    func time(_ date: Date) -> String { date.formatted(style.hour(.twoDigits(amPM: .omitted)).minute(.twoDigits)) }
    func moment(_ date: Date) -> String { day(date) + " " + time(date) }
    func span(_ extent: Range<Date>) -> String {
        let sameDay = calendar.isDate(extent.lowerBound, inSameDayAs: extent.upperBound.addingTimeInterval(-1))
        return sameDay ? moment(extent.lowerBound) + "–" + time(extent.upperBound) : moment(extent.lowerBound) + " – " + moment(extent.upperBound)
    }
    /// Whole days, with the last one as it is called and not the midnight after it.
    func days(_ range: Range<Date>) -> String {
        let last = range.upperBound.addingTimeInterval(-1)
        return calendar.isDate(range.lowerBound, inSameDayAs: last) ? day(last) : day(range.lowerBound) + " – " + day(last)
    }
    func number(_ value: Int) -> String { value.formatted(.number.locale(calendar.locale ?? .current)) }
}

extension SourceID {
    /// What the interface calls a source.
    var title: String {
        switch self {
        case "claude-code": "Claude Code"
        case "codex": "Codex"
        case "pi": "Pi"
        case "grok-build": "Grok Build"
        case "capture": "Capture"
        case .t3Code: "T3 Code"
        default: rawValue
        }
    }
}

extension ActivityKind {
    /// Kinds that have words to find.
    static let searchable: [ActivityKind] = [.ownerTurn, .agentTurn, .screenText, .clipboard]

    /// A prompt is not called the owner's: not every source shows who typed it.
    var title: String {
        switch self {
        case .ownerTurn: "Prompt"
        case .agentTurn: "Agent reply"
        case .screenText: "Screen text"
        case .clipboard: "Clipboard"
        default: rawValue.prefix(1).uppercased() + rawValue.dropFirst().replacingOccurrences(of: "-", with: " ")
        }
    }
    var pluralTitle: String {
        switch self {
        case .ownerTurn: "prompts"
        case .agentTurn: "agent replies"
        case .screenText: "screen text"
        default: title.lowercased()
        }
    }
}

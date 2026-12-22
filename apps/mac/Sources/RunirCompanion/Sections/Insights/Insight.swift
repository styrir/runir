import Foundation
import RunirSources

struct Insight: Sendable {
    enum Kind: String, CaseIterable, Sendable {
        case commands, corrections, folders
    }

    struct Evidence: Sendable {
        let time: Date
        let earlier: Date?
        let source: SourceID
    }

    let kind: Kind
    let tool: InstalledTool
    let evidence: [Evidence]
    let fragment: String?

    private enum Threshold {
        static let days = 7 // A full working week, including weekends.
        static let occurrences = 3 // A second attempt alone can just be a retry.
        static let promptBytes = 512 // Skip long briefs and pasted transcripts.
        static let restartMs: Int64 = 300_000 // Five minutes keeps the two starts close to one another.
        static let requestWords = 4 // Short greetings and confirmations often repeat by chance.
        static let fragmentBytes = 32 // At most a short, recognizable label. Never show arguments or paths.
        static let terms = 2 // A single shared word is too easily incidental.
    }

    static func window(now: Date, calendar: Calendar) -> Range<Int64> {
        let today = calendar.startOfDay(for: now)
        let start = calendar.date(byAdding: .day, value: 1 - Threshold.days, to: today)!
        return start.milliseconds..<(now.milliseconds + 1)
    }

    private static func words(_ text: String) -> Set<String> {
        Set(text.lowercased().split { !$0.isLetter && !$0.isNumber }.map(String.init))
    }

    /// Only count chains written in prompts. A tool call records a tool's
    /// name, which cannot tell us which command (if any) actually ran.
    private static func commands(_ text: String) -> (match: String, quote: Bool)? {
        guard text.contains("&&") || text.contains("|") else { return nil }
        let steps = text.replacingOccurrences(of: "&&", with: "|").components(separatedBy: "|")
        var names: [String] = [], subcommands: [String] = []
        for step in steps {
            // Decline shell syntax we cannot interpret, including a quoted pipe.
            guard step.wholeMatch(of: /[\w.\/:=~ \t-]+/) != nil else { return nil }
            let tokens = step.split(whereSeparator: \.isWhitespace)
            guard let name = tokens.first, name.wholeMatch(of: /[a-zA-Z][\w-]*/) != nil else { return nil }
            names.append(String(name))
            if let verb = tokens.dropFirst().first, verb.wholeMatch(of: /[a-zA-Z][\w-]*/) != nil {
                subcommands.append(String(verb))
            }
        }
        if Set(names).count > 1 { return (names.joined(separator: " → "), true) }
        // With a single executable require distinct subcommands too. They
        // could be positional arguments, so never display them.
        guard subcommands.count == names.count, Set(subcommands).count > 1 else { return nil }
        return (([names[0]] + subcommands).joined(separator: " "), false)
    }

    private struct Session: Hashable {
        let source: SourceID
        let id: String
    }

    private static func replacement(_ text: String, after reply: ActivityRecord) -> String? {
        guard reply.kind == .agentTurn, !text.contains(where: \.isNewline),
              let edit = text.wholeMatch(of: /(.+?)\s+(?:->|→)\s+(.+)/),
              edit.1 != edit.2, reply.text.contains(edit.1), !reply.text.contains(edit.2) else { return nil }
        return String(edit.2)
    }

    static func cards(records: [ActivityRecord], inventory: [InstalledTool], now: Date, calendar: Calendar) -> [Insight] {
        let range = window(now: now, calendar: calendar)
        let today = calendar.startOfDay(for: now)
        // All terms must match. Prefer a focused tool to a passing
        // mention in a longer catalogue of unrelated capabilities.
        let tools = inventory.map { ($0, words($0.name + " " + $0.description)) }
            .sorted { ($0.1.count, $0.0.name) < ($1.1.count, $1.0.name) }
        var previous: [Session: ActivityRecord] = [:]
        var openings: [SourceID: [String: ActivityRecord]] = [:]
        var selected: [Kind: (key: String, tool: InstalledTool, fragment: String?)] = [:]
        var groups: [Kind: [String: [Evidence]]] = [:]

        // Keep the first qualifying pattern of each kind for the day. Later
        // activity can add evidence without rotating another card into its slot.
        func count(_ kind: Kind, key: String, match: String, record: ActivityRecord, earlier: Date? = nil, quote: Bool = true) {
            if let choice = selected[kind], choice.key != key { return }
            groups[kind, default: [:]][key, default: []].append(Evidence(time: record.start, earlier: earlier, source: record.source))
            guard selected[kind] == nil, record.start >= today,
                  let evidence = groups[kind]?[key], evidence.count >= Threshold.occurrences else { return }
            let terms = words(match)
            guard terms.count >= Threshold.terms, let tool = tools.first(where: { terms.isSubset(of: $0.1) })?.0 else { return }
            let show = quote && kind != .folders && match.utf8.count <= Threshold.fragmentBytes &&
                match.allSatisfy { $0.isLetter || $0.isNumber || " →-_".contains($0) }
            selected[kind] = (key, tool, show ? match : nil)
        }

        for record in records.sorted(by: { ($0.startMs, $0.id) < ($1.startMs, $1.id) }) where range.contains(record.startMs) {
            let session = record.sessionID.map { Session(source: record.source, id: $0) }
            let prior = session.flatMap { previous.updateValue(record, forKey: $0) }
            guard record.kind == .ownerTurn, !record.isAutomatedPrompt, record.text.utf8.count <= Threshold.promptBytes,
                  ![.parentAgent, .automated].contains(StretchBuilder.PromptOrigin.inferred(from: record)) else { continue }
            // A quick restart is observable. Whether the original folder was
            // wrong is not. Pair first visible turns once, within one source.
            if let session, prior == nil, let folder = record.workingFolder, folder.hasPrefix("/"),
               words(record.text).count >= Threshold.requestWords {
                let first = openings[session.source, default: [:]].updateValue(record, forKey: record.text)
                if let first, let old = first.workingFolder, old != folder,
                   first.startMs < record.startMs, record.startMs - first.startMs <= Threshold.restartMs {
                    openings[session.source]?[record.text] = nil
                    count(.folders, key: old + "\0" + folder, match: "working directory",
                          record: record, earlier: first.start)
                }
            }
            if let chain = commands(record.text) {
                count(.commands, key: chain.match, match: chain.match, record: record, quote: chain.quote)
            } else if let prior, prior.startMs < record.startMs, let edit = replacement(record.text, after: prior) {
                count(.corrections, key: record.text, match: edit, record: record, earlier: prior.start)
            }
        }
        return Kind.allCases.compactMap { kind in
            guard let choice = selected[kind], let evidence = groups[kind]?[choice.key] else { return nil }
            return Insight(kind: kind, tool: choice.tool, evidence: evidence, fragment: choice.fragment)
        }
    }
}

/// Persist only the kind and the day, never evidence or derived text.
struct InsightDismissals {
    let defaults: UserDefaults

    func dismiss(_ kind: Insight.Kind, on date: Date, calendar: Calendar) {
        defaults.set(calendar.startOfDay(for: date), forKey: "insights.dismiss.\(kind.rawValue)")
    }

    func mute(_ kind: Insight.Kind) {
        defaults.set(true, forKey: "insights.mute.\(kind.rawValue)")
    }

    func hidden(on date: Date, calendar: Calendar) -> Set<Insight.Kind> {
        Set(Insight.Kind.allCases.filter {
            defaults.bool(forKey: "insights.mute.\($0.rawValue)") ||
                defaults.object(forKey: "insights.dismiss.\($0.rawValue)") as? Date == calendar.startOfDay(for: date)
        })
    }
}

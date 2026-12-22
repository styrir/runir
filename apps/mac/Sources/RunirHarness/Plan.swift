import Foundation

/// One source, one check and one scenario. A check with a known failure is one
/// item for all scenarios, as it may fail in only some of them.
public struct PlanItem: Sendable, CustomStringConvertible {
    let subject: Subject
    let check: Check
    let scenarios: [Scenario]
    let known: [SourceSettings.Known]
    let stays: Set<String>
    let today: Day

    public var description: String {
        ([subject.description, check.name] + (scenarios.count == 1 ? [scenarios[0].id] : ["\(scenarios.count) scenarios"])).joined(separator: " · ")
    }

    /// What is left to act on: problems nobody knows, and known ones that are
    /// gone or overdue.
    public func run() throws -> Outcome {
        var found = Outcome()
        for scenario in scenarios {
            let outcome = try check.run(subject, scenario, Lab(stays: stays))
            found.problems += outcome.problems
            found.trace += outcome.trace
        }
        var left = Outcome()
        left.trace = found.trace
        left.problems = found.problems.filter { problem in !known.contains { $0.at.contains { problem.at.hasPrefix($0) } } }
        for entry in known {
            for place in entry.at where !found.problems.contains(where: { $0.at.hasPrefix(place) }) {
                left.fail("known: \(place)", expected: "to fail, until \(entry.contract) fixes \(entry.finding)", found: "it no longer does; remove it from \(subject)/source.json")
            }
            if let until = Day(entry.until), until < today {
                left.fail("known: \(entry.at.joined(separator: ", "))", expected: "fixed by \(entry.contract) before the end of \(until)", found: "the date has passed")
            }
        }
        left.trace += found.problems.filter { !left.problems.contains($0) }.map { "known: \($0.at): \($0.found)" }
        return left
    }
}

public enum Plan {
    /// Everything that runs on each change.
    public static func everyChange(
        _ subjects: [Subject], _ checks: [Check], corpus: Corpus = .standard, today: Day = Day(Date())
    ) throws -> [PlanItem] {
        try subjects.flatMap { subject in
            let settings = try corpus.settings(of: subject), scenarios = try corpus.scenarios(of: subject)
            return checks.filter { $0.pace == .everyChange && settings.exempt?[$0.name] == nil }.flatMap { check in
                let known = (settings.known ?? []).filter { $0.check == check.name }
                let groups = known.isEmpty ? scenarios.map { [$0] } : [scenarios]
                return groups.map {
                    PlanItem(subject: subject, check: check, scenarios: $0, known: known, stays: Set((settings.stays ?? []).map(\.where)), today: today)
                }
            }
        }
    }
}

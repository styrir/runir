import Foundation

/// The only code that writes an expected file: one named scenario at a time.
public enum Accept {
    /// Returns what changed, line by line; empty if nothing did.
    @discardableResult
    public static func accept(
        _ name: String, subjects: [Subject] = allSubjects, checks: [Check] = allChecks, corpus: Corpus = .standard, today: Day = Day(Date())
    ) throws -> [String] {
        let found = try subjects.flatMap { subject in try corpus.scenarios(of: subject).map { (subject, $0) } }
            .filter { $0.1.id == name || $0.1.id.hasSuffix("/" + name) }
        guard found.count == 1, let (subject, scenario) = found.first else {
            throw CorpusError(found.isEmpty ? "there is no scenario \(name)" : "\(name) is more than one: \(found.map(\.1.id).joined(separator: ", "))")
        }
        let failing = try Plan.everyChange([subject], checks, corpus: corpus, today: today)
            .filter { $0.check.name != Check.golden.name && $0.scenarios.contains { $0.id == scenario.id } }
            .compactMap { item in
                let outcome = try item.run()
                return outcome.problems.isEmpty ? nil : "\(item)\(outcome.summary)"
            }
        guard failing.isEmpty else { throw CorpusError("not accepted, as other checks fail:\n" + failing.joined(separator: "\n")) }

        let text = try Golden(subject, scenario, Lab()).text
        let leaks = try corpus.settings(of: subject).knownLeaks
        if let name = scenario.markers(.excluded).first(where: { text.contains($0.braced) && !leaks.contains("\($0)") }) {
            throw CorpusError("not accepted, as \(name) is in the output")
        }
        guard text.count(where: { $0 == "\n" }) <= Golden.lineLimit else {
            throw CorpusError("not accepted, as it is longer than \(Golden.lineLimit) lines; split the scenario")
        }
        let old = (try? String(contentsOf: scenario.expectedFile, encoding: .utf8)) ?? ""
        guard text != old else { return [] }
        try Data(text.utf8).write(to: scenario.expectedFile, options: .atomic)
        return changes(from: old, to: text)
    }

    private static func changes(from old: String, to new: String) -> [String] {
        func lines(_ text: String) -> [Substring] { text.split(separator: "\n") }
        let difference = lines(new).difference(from: lines(old))
        let removals = difference.removals.map { change -> (Int, String) in if case .remove(let at, let line, _) = change { (at, "-\(at + 1): \(line)") } else { (0, "") } }
        let insertions = difference.insertions.map { change -> (Int, String) in if case .insert(let at, let line, _) = change { (at, "+\(at + 1): \(line)") } else { (0, "") } }
        return (removals + insertions).sorted { $0.0 < $1.0 }.map(\.1)
    }
}

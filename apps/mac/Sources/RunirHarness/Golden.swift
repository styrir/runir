import Foundation
import RunirSources

/// What a scenario gave, in a form a person can review: markers by name, places
/// as line numbers, nothing that is zero or empty.
struct Golden: Codable, Equatable {
    /// The counts of each ingest, by the names `IngestReport` has for them.
    var ingests: [[String: Int]] = []
    var records: [[String: String]] = []

    static let lineLimit = 300

    /// Plays the scenario.
    init(_ subject: Subject, _ scenario: Scenario, _ lab: Lab) throws {
        let store = try lab.store("golden")
        try lab.play(scenario, subject, store) { _, report in
            if let report { ingests.append(Self.counts(report)) }
        }
        let newer = try Self.columnsWithoutAField(of: store)
        let files = scenario.files(lab.markers)
        records = try store.records().sorted { ($0.startMs, $0.sourceReference) < ($1.startMs, $1.sourceReference) }.map { record in
            var entry = Self.entry(record, root: lab.workspace.source.path + "/", files: files)
            entry.merge(newer[record.id] ?? [:]) { own, _ in own }
            return entry.mapValues { lab.markers.named($0, scenario.markers) }
        }
    }

    init(reading file: URL) throws { self = try JSONDecoder().decode(Self.self, from: Data(contentsOf: file)) }

    var text: String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        // Dictionaries of text and numbers always encode.
        return String(decoding: try! encoder.encode(self), as: UTF8.self) + "\n"
    }

    /// Read off the report itself, so a count added to it shows up here.
    private static func counts(_ report: IngestReport) -> [String: Int] {
        var counts: [String: Int] = [:]
        for case (let name?, let value) in Mirror(reflecting: report).children {
            let count = value as? Int ?? (value as? [Any])?.count ?? (value as? Bool).map { $0 ? 1 : 0 } ?? 0
            if count != 0 { counts[name] = count }
        }
        if report.erasure != .complete { counts["erasureHeldUp"] = 1 }
        return counts
    }

    private static func entry(_ record: ActivityRecord, root: String, files: [String: Data]) -> [String: String] {
        var entry = Dictionary(uniqueKeysWithValues: record.fields.map { ($0.name, $0.value) }.filter { !$0.1.isEmpty })
        entry["original"] = nil
        entry["at"] = time(record.startMs)
        if record.endMs != record.startMs { entry["until"] = time(record.endMs) }
        if case .file(let path, let offset) = record.original {
            let name = path.hasPrefix(root) ? String(path.dropFirst(root.count)) : "a file outside the source"
            entry["from"] = "\(name):\(files[name].flatMap { line(at: offset, in: $0) } ?? "not the start of a line")"
        }
        return entry
    }

    private static func time(_ ms: Int64) -> String {
        Date(timeIntervalSince1970: Double(ms) / 1000).formatted(Date.ISO8601FormatStyle(includingFractionalSeconds: true))
    }

    /// The number, from 1, of the line that starts at an offset.
    static func line(at offset: Int64, in data: Data) -> String? {
        guard offset == 0 || (0..<data.count).contains(Int(offset)) && data[data.startIndex + Int(offset) - 1] == 0x0A else { return nil }
        return String(data.prefix(Int(offset)).count { $0 == 0x0A } + 1)
    }

    /// Columns the store has and this harness has never heard of, by record. A
    /// field added to the store is thus reviewed without changing the harness.
    private static func columnsWithoutAField(of store: ActivityStore) throws -> [String: [String: String]] {
        let known: Set = [
            "row", "id", "source", "source_reference", "session_id", "kind", "detail", "start_ms", "end_ms", "working_folder", "branch",
            "started_from", "app_name", "app_id", "window_title", "address", "original_path", "original_offset", "original_row",
            "project_id", "project_confidence", "project_rule", "text"
        ]
        guard let table = try StoreFiles(of: store).tables().first(where: { $0.name == "records" }),
              let id = table.columns.firstIndex(of: "id") else { return [:] }
        var found: [String: [String: String]] = [:]
        for row in table.rows {
            for (column, value) in zip(table.columns, row) where !known.contains(column) {
                if let value, !value.isEmpty, value != "0" { found[row[id] ?? "", default: [:]][column] = value }
            }
        }
        return found
    }

    /// One problem per record or ingest that is not as reviewed.
    func compare(with expected: Golden) -> Outcome {
        var outcome = Outcome()
        func show<Value>(_ entry: [String: Value]?) -> String {
            entry.map { $0.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: ", ") } ?? "nothing"
        }
        for index in 0..<max(ingests.count, expected.ingests.count) {
            let (want, have) = (expected.ingests.dropFirst(index).first, ingests.dropFirst(index).first)
            if want != have { outcome.fail("ingest \(index + 1)", expected: show(want), found: show(have)) }
        }
        func byReference(_ records: [[String: String]]) -> [String: [String: String]] {
            Dictionary(records.map { ($0["reference"] ?? "", $0) }) { first, _ in first }
        }
        let (want, have) = (byReference(expected.records), byReference(records))
        for reference in Set(want.keys).union(have.keys).sorted() where want[reference] != have[reference] {
            // Only what differs.
            func rest(_ own: [String: String]?, _ other: [String: String]?) -> [String: String]? { own?.filter { other?[$0.key] != $0.value } }
            outcome.fail("record \(reference)", expected: show(rest(want[reference], have[reference])), found: show(rest(have[reference], want[reference])))
        }
        if outcome.problems.isEmpty, self != expected { outcome.fail("order", expected: "the reviewed order", found: "another") }
        return outcome
    }
}

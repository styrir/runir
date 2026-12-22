import Foundation
@testable import RunirHarness

/// A copy of the reference corpus that a test may change.
final class CorpusCopy {
    let corpus: Corpus
    let scenario = "reference/v1/two-sessions"
    init() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("runir-corpus-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.copyItem(at: referenceCorpus.root, to: root)
        corpus = Corpus(root: root)
    }
    deinit { try? FileManager.default.removeItem(at: corpus.root) }

    func url(_ path: String) -> URL { corpus.root.appendingPathComponent(path) }
    var expected: URL { url("\(scenario)/expected.json") }

    func replace(_ old: String, with new: String, in path: String) throws {
        let text = try String(contentsOf: url(path), encoding: .utf8)
        precondition(text.contains(old))
        try Data(text.replacingOccurrences(of: old, with: new).utf8).write(to: url(path))
    }

    /// Gives `source.json` another key, or a key another value.
    func set(_ key: String, _ json: String) throws {
        let file = url("reference/source.json")
        var settings = try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as! [String: Any]
        settings[key] = try JSONSerialization.jsonObject(with: Data(json.utf8))
        try JSONSerialization.data(withJSONObject: settings).write(to: file)
    }

    func accept(_ subject: Subject = healthy) throws -> [String] { try Accept.accept(scenario, subjects: [subject], corpus: corpus) }
    func plan(_ subject: Subject = healthy, _ check: String, today: String = "2026-12-16") throws -> [PlanItem] {
        try Plan.everyChange([subject], allChecks.filter { $0.name == check }, corpus: corpus, today: Day(today)!)
    }
}

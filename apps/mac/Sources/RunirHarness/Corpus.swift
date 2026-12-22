import Foundation

/// Something is wrong with the corpus, not with a source.
public struct CorpusError: Error, CustomStringConvertible {
    public let description: String
    public init(_ description: String) { self.description = description }
}

/// Invented inputs and reviewed expected outputs:
/// `<source>/source.json` and `<source>/<era>/<scenario>/{scenario.json,input/,expected.json}`.
public struct Corpus: Sendable {
    public let root: URL
    public init(root: URL) { self.root = root.standardizedFileURL }

    /// `apps/mac/Corpora`, beside the sources this was built from.
    public static let standard = Corpus(root: URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Corpora", isDirectory: true))

    func settings(of subject: Subject) throws -> SourceSettings {
        try SourceSettings(reading: root.appendingPathComponent("\(subject)/source.json"), for: subject)
    }

    /// Every scenario of a source, in order.
    public func scenarios(of subject: Subject) throws -> [Scenario] {
        let folder = root.appendingPathComponent(subject.description, isDirectory: true)
        let found = try Self.folders(in: folder).flatMap { era in
            try Self.folders(in: era).map { try Scenario(folder: $0, id: "\(subject)/\(era.lastPathComponent)/\($0.lastPathComponent)") }
        }
        guard !found.isEmpty else { throw CorpusError("\(subject) has no scenario") }
        return found
    }

    static func folders(in folder: URL) throws -> [URL] {
        try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.isDirectoryKey], options: .skipsHiddenFiles)
            .filter { try $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
    }
}

/// `source.json`: what the suite may not guess about a source.
struct SourceSettings: Decodable, Sendable {
    /// A span of versions of the tool with one file layout.
    struct Era: Decodable, Sendable { let versions: String, seenIn: String }

    /// A failure that has an owner. The check still runs. Every place listed has
    /// to fail, and nothing else may.
    struct Known: Decodable, Sendable {
        let check: String
        /// What the failing problems' `at` begins with.
        let at: [String]
        /// Which reviewed finding it is.
        let finding: String
        /// Which contract fixes it.
        let contract: String
        /// The last day it is accepted, as 2027-01-31.
        let until: String
    }
    /// A place a `meta` marker may remain after Forget, as `table.column`.
    struct Stay: Decodable, Sendable { let `where`: String, why: String }

    let name: String
    let eras: [String: Era]
    /// Checks that do not apply, and why.
    let exempt: [String: String]?
    let known: [Known]?
    let stays: [Stay]?

    init(reading file: URL, for subject: Subject) throws {
        func refuse(_ reason: String) -> CorpusError { CorpusError("\(subject)/source.json \(reason)") }
        let data = try Data(contentsOf: file)
        try CorpusJSON.requireKeys(["name", "eras"], optional: ["exempt", "known", "stays"], in: data, of: "\(subject)/source.json")
        self = try JSONDecoder().decode(Self.self, from: data)
        let folders = try Corpus.folders(in: file.deletingLastPathComponent()).map(\.lastPathComponent)
        guard Set(folders) == Set(eras.keys) else { throw refuse("does not list the same eras as there are folders") }
        for entry in known ?? [] {
            guard !entry.at.isEmpty, !entry.finding.isEmpty, entry.contract.wholeMatch(of: /vk-\d+/) != nil,
                  Day(entry.until) != nil else { throw refuse("has a known entry without a place, finding, contract or end date") }
        }
        guard (stays ?? []).allSatisfy({ !$0.why.isEmpty }) else { throw refuse("lets something stay without saying why") }
        try validate(for: subject)
    }

    /// Held against all checks there are, so that a misspelt name is noticed.
    private func validate(for subject: Subject) throws {
        let named = Dictionary(uniqueKeysWithValues: allChecks.map { ($0.name, $0) })
        for (check, reason) in exempt ?? [:] {
            guard let check = named[check] else { throw CorpusError("\(subject)/source.json exempts a check that does not exist: \(check)") }
            guard !check.isMandatory else { throw CorpusError("\(subject)/source.json exempts \(check), which accepts no exemption") }
            guard !reason.isEmpty else { throw CorpusError("\(subject)/source.json exempts \(check) without a reason") }
        }
        for entry in known ?? [] where named[entry.check] == nil {
            throw CorpusError("\(subject)/source.json knows a failure of a check that does not exist: \(entry.check)")
        }
    }
}

/// A calendar day, as 2027-01-31.
public struct Day: Comparable, Sendable, CustomStringConvertible {
    public let description: String
    public init?(_ text: String) {
        guard text.wholeMatch(of: /\d{4}-\d\d-\d\d/) != nil,
              let date = try? Date.ISO8601FormatStyle().year().month().day().parse(text), Day(date).description == text else { return nil }
        description = text
    }
    public init(_ date: Date) { description = date.formatted(Date.ISO8601FormatStyle().year().month().day()) }
    public static func < (a: Self, b: Self) -> Bool { a.description < b.description }
}

/// One invented situation: files, and what happens to them.
public struct Scenario: Sendable, CustomStringConvertible {
    enum Step: Sendable {
        /// Lays the input. With a marker, its file ends in the middle of it.
        case write(stopInside: MarkerName?)
        /// Adds what `stopInside` held back.
        case appendTheRest
        case ingest
    }

    /// `<source>/<era>/<scenario>`.
    public let id: String
    public let title: String
    /// What would break if this did.
    public let protects: String
    let steps: [Step]
    let inputs: [String: Template]
    let expectedFile: URL
    public var description: String { id }

    init(folder: URL, id: String) throws {
        do {
            self.id = id
            expectedFile = folder.appendingPathComponent("expected.json")
            let data = try Data(contentsOf: folder.appendingPathComponent("scenario.json"))
            try CorpusJSON.requireKeys(["title", "protects", "from", "steps"], in: data, of: "scenario.json")
            let file = try JSONDecoder().decode(File.self, from: data)
            (title, protects) = (file.title, file.protects)

            let input = folder.appendingPathComponent("input", isDirectory: true)
            var inputs: [String: Template] = [:]
            for path in try Self.files(under: input) {
                do { inputs[path] = try Template(Data(contentsOf: input.appendingPathComponent(path))) } catch {
                    throw CorpusError("input/\(path) \(error)")
                }
            }
            guard !inputs.isEmpty else { throw CorpusError("has no input") }
            self.inputs = inputs
            steps = try file.steps.map { try Self.step($0, inputs: inputs) }
        } catch let error as CorpusError {
            throw CorpusError("\(id): \(error)")
        }
    }

    private struct File: Decodable {
        let title: String, protects: String, from: [String], steps: [[String: Argument]]
    }
    private enum Argument: Decodable {
        case text(String), nothing
        init(from decoder: Decoder) throws {
            let container = try decoder.singleValueContainer()
            if let text = try? container.decode(String.self) { self = .text(text) } else {
                guard try container.decode([String: String].self).isEmpty else { throw CorpusError("a step has settings nobody reads") }
                self = .nothing
            }
        }
    }

    private static func step(_ fields: [String: Argument], inputs: [String: Template]) throws -> Step {
        switch (fields["write"], fields["append"], fields["ingest"], fields["stopInside"], fields.count) {
        case (.text("input"), nil, nil, nil, 1): return .write(stopInside: nil)
        case (.text("input"), nil, nil, .text(let text), 2):
            guard let name = MarkerName(text), inputs.values.filter({ $0.names.contains(name) }).count == 1 else {
                throw CorpusError("stops inside a marker that is not in exactly one file: \(text)")
            }
            return .write(stopInside: name)
        case (nil, .text("the rest"), nil, nil, 1): return .appendTheRest
        case (nil, nil, .nothing, nil, 1): return .ingest
        default: throw CorpusError("has a step that is not write, append or ingest: \(fields.keys.sorted().joined(separator: ", "))")
        }
    }

    /// Paths below a folder, leaving out what Finder adds.
    static func files(under folder: URL) throws -> [String] {
        try FileManager.default.subpathsOfDirectory(atPath: folder.path).filter {
            var isFolder: ObjCBool = false
            return FileManager.default.fileExists(atPath: folder.appendingPathComponent($0).path, isDirectory: &isFolder)
                && !isFolder.boolValue && !$0.hasSuffix(".DS_Store")
        }.sorted()
    }

    var markers: [MarkerName] { Set(inputs.values.flatMap(\.names)).sorted() }
    func markers(_ kind: MarkerName.Kind) -> [MarkerName] { markers.filter { $0.kind == kind } }

    /// The finished input, filled in.
    func files(_ markers: Markers) -> [String: Data] { inputs.mapValues { $0.filled(markers) } }

    /// The file with the most included markers: the one worth changing.
    var mainFile: String {
        inputs.keys.sorted().max { a, b in
            func count(_ path: String) -> Int { inputs[path]!.names.filter { $0.kind == .included }.count }
            return count(a) < count(b)
        }!
    }
}

enum CorpusJSON {
    /// Refuses keys nobody reads: a misspelt one would otherwise do nothing.
    static func requireKeys(_ required: Set<String>, optional: Set<String> = [], in data: Data, of name: String) throws {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw CorpusError("\(name) is not a JSON object") }
        let keys = Set(object.keys)
        guard keys.isSuperset(of: required) else { throw CorpusError("\(name) lacks \(required.subtracting(keys).sorted().joined(separator: ", "))") }
        let unknown = keys.subtracting(required).subtracting(optional)
        guard unknown.isEmpty else { throw CorpusError("\(name) has keys nobody reads: \(unknown.sorted().joined(separator: ", "))") }
    }
}

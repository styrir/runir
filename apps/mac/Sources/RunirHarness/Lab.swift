import Darwin
import Foundation
import RunirSources

/// A private folder that goes away with the last one who uses it.
public final class Workspace: Sendable {
    public let root: URL
    /// What the adapter is pointed at.
    public var source: URL { root.appendingPathComponent("source", isDirectory: true) }
    /// Files no adapter has any business reading.
    var outside: URL { root.appendingPathComponent("outside", isDirectory: true) }

    public init() throws {
        let made = FileManager.default.temporaryDirectory.appendingPathComponent("runir-harness-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: made, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        // The real path, so it can be compared with what an adapter reports.
        guard let resolved = realpath(made.path, nil) else { throw CocoaError(.fileNoSuchFile) }
        defer { free(resolved) }
        root = URL(fileURLWithPath: String(cString: resolved), isDirectory: true)
        for folder in [source, outside] { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false) }
    }

    deinit { try? FileManager.default.removeItem(at: root) }
}

/// Private folder, markers, stores and raw reads of them, for one check.
public final class Lab: Sendable {
    public let workspace: Workspace
    public let seed: String
    /// Places, as `table.column`, where a `meta` marker may remain after Forget.
    let stays: Set<String>
    public init(seed: String = "1", stays: Set<String> = []) throws {
        workspace = try Workspace()
        self.seed = seed
        self.stays = stays
    }

    /// The letters that stand for a marker, such as `in:owner-prompt`.
    public func marker(_ name: String) -> String { MarkerName(name).map(markers.value) ?? "" }
    var markers: Markers { Markers(seed: seed) }

    /// A fresh folder with the same markers.
    func another() throws -> Lab { try Lab(seed: seed, stays: stays) }

    func lay(_ subject: Subject, _ files: [String: Data]) throws { try lay(subject, .lay, files) }
    func lay(_ subject: Subject, _ manner: CorpusFiles.Manner, _ files: [String: Data]) throws {
        try subject.lay(CorpusFiles(manner, files), workspace.source)
    }

    func store(_ name: String) throws -> ActivityStore {
        try ActivityStore(directory: workspace.root.appendingPathComponent("stores/\(name)", isDirectory: true))
    }

    /// A new store with what one reading of the source as it is now gives.
    func freshStore(_ name: String, _ subject: Subject) throws -> ActivityStore {
        let store = try store(name)
        let report = try store.ingest(from: subject.adapter(workspace.source))
        guard report.failedInputs.isEmpty else { throw CorpusError("\(subject) could not read \(report.failedInputs.count) of its own files") }
        return store
    }

    /// Does what the scenario says. `after` runs after every step, counted from 1.
    func play(
        _ scenario: Scenario, _ subject: Subject, _ store: ActivityStore,
        after: (_ step: Int, _ report: IngestReport?) throws -> Void = { _, _ in }
    ) throws {
        let whole = scenario.files(markers)
        var rest: [String: Data] = [:]
        for (index, step) in scenario.steps.enumerated() {
            var report: IngestReport?
            switch step {
            case .write(let name):
                var now = whole
                if let name, let (path, template) = scenario.inputs.first(where: { $0.value.names.contains(name) }),
                   let cut = template.middle(of: name), let bytes = whole[path] {
                    now[path] = bytes.prefix(cut)
                    rest[path] = Data(bytes.dropFirst(cut))
                }
                try lay(subject, now)
            case .appendTheRest:
                try lay(subject, .append, rest)
                rest = [:]
            case .ingest:
                report = try store.ingest(from: subject.adapter(workspace.source))
            }
            try after(index + 1, report)
        }
    }
}

/// Runs an adapter as the app would, but lets the harness in between.
struct Interposed: SourceAdapter {
    let base: any SourceAdapter
    var arrange: @Sendable ([SourceInput]) -> [SourceInput] = { $0 }
    /// Runs before each read. Throwing makes the read fail.
    var beforeReading: @Sendable () throws -> Void = {}
    /// True while the adapter itself is at work.
    var isReading = Shared(false)
    /// Sees each batch on its way to the store.
    var afterReading: @Sendable (SourceBatch, SourceCursor?) -> Void = { _, _ in }

    var source: SourceID { base.source }
    func inputs() throws -> [SourceInput] { arrange(try base.inputs()) }
    func read(_ input: SourceInput, after cursor: SourceCursor?) throws -> SourceBatch {
        try beforeReading()
        isReading.with { $0 = true }
        defer { isReading.with { $0 = false } }
        let batch = try base.read(input, after: cursor)
        afterReading(batch, cursor)
        return batch
    }
    func deletedReferences(among references: [String]) throws -> Set<String> { try base.deletedReferences(among: references) }
}

/// A value two closures may share.
final class Shared<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value
    init(_ value: Value) { self.value = value }
    func with<Result>(_ work: (inout Value) throws -> Result) rethrows -> Result { try lock.withLock { try work(&value) } }
}

extension ActivityRecord {
    /// Every field that holds words, by name.
    var fields: [(name: String, value: String)] {
        var pointer: [(String, String?)] = []
        switch original {
        case .file(let path, _): pointer = [("original", path)]
        case .row(let database, let id): pointer = [("original", database), ("original row", id)]
        case nil: break
        }
        let all: [(String, String?)] = [
            ("reference", sourceReference), ("session", sessionID), ("kind", kind.rawValue), ("detail", detail),
            ("folder", workingFolder), ("branch", branch), ("started from", startedFrom), ("app", appName), ("app id", appID),
            ("title", windowTitle), ("address", address), ("text", text), ("project", project?.projectID)
        ] + pointer
        return all.compactMap { name, value in value.map { (name, $0) } }
    }

    /// Equal but for where the original is.
    func isSameApartFromPlace(as other: ActivityRecord) -> Bool {
        (startMs, endMs) == (other.startMs, other.endMs)
            && fields.filter { !$0.name.hasPrefix("original") }.elementsEqual(other.fields.filter { !$0.name.hasPrefix("original") }) { $0 == $1 }
    }

    /// What search is meant to find it by.
    var searchable: String { [text, windowTitle ?? "", address ?? ""].joined(separator: "\n") }
}

/// How the records of two stores differ, or nil. References only, never text.
func difference(
    expected: [ActivityRecord], found: [ActivityRecord], allowingMore: Bool = false,
    by same: (ActivityRecord, ActivityRecord) -> Bool = { $0 == $1 }
) -> String? {
    let have = Dictionary(uniqueKeysWithValues: found.map { ($0.id, $0) })
    let want = Set(expected.map(\.id))
    var parts: [String] = []
    func add(_ what: String, _ records: [ActivityRecord]) {
        guard let first = records.first else { return }
        parts.append("\(records.count) \(what), such as \(first.sourceReference)")
    }
    add("missing", expected.filter { have[$0.id] == nil })
    let changed = expected.filter { record in have[record.id].map { !same(record, $0) } ?? false }
    add("different", changed)
    if let first = changed.first, let other = have[first.id] {
        func named(_ record: ActivityRecord) -> [String: String] { Dictionary(record.fields.map { ($0.name, $0.value) }) { $1 } }
        let (a, b) = (named(first), named(other))
        let names = Set(a.keys).union(b.keys).filter { a[$0] != b[$0] }.sorted()
        parts.append("there it is the \(names.isEmpty ? "time, offset or a newer field" : names.joined(separator: ", "))")
    }
    if !allowingMore { add("too many", found.filter { !want.contains($0.id) }) }
    return parts.isEmpty ? nil : parts.joined(separator: "; ")
}

import Foundation
import TestSupport
@testable import MinniCore
import RunirCaptureSource
@testable import RunirSources

// All fixtures here are invented.

/// A capture folder filled through the capture agent's own code, and an
/// activity store beside it. Removed when the test ends.
final class CaptureSandbox {
    let root: URL
    let folder: URL
    let activity: ActivityStore
    private var opened: EventStore?

    init() throws {
        let made = FileManager.default.temporaryDirectory.appendingPathComponent("runir-capture-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: made, withIntermediateDirectories: true)
        // The real path, as the adapter gives it.
        let resolved = realpath(made.path, nil)!
        root = URL(fileURLWithPath: String(cString: resolved), isDirectory: true)
        free(resolved)
        folder = root.appendingPathComponent("capture folder", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        activity = try ActivityStore(directory: root.appendingPathComponent("activity", isDirectory: true))
        try allow("example.editor", "com.apple.Safari")
        _ = try store()
    }
    deinit {
        opened = nil
        try? FileManager.default.removeItem(at: root)
    }

    /// The agent's store, opened in this process. The adapter refuses to work
    /// beside it, so `ingest` closes it first.
    func store() throws -> EventStore {
        if let opened { return opened }
        let store = try EventStore(directory: folder)
        opened = store
        return store
    }
    func quit() { opened = nil }

    var adapter: CaptureSourceAdapter { CaptureSourceAdapter(directory: folder) }
    var database: URL { folder.appendingPathComponent("minni.sqlite") }
    @discardableResult func ingest() throws -> IngestReport {
        quit()
        return try activity.ingest(from: adapter)
    }
    /// The ids of the events in the activity store.
    func events() throws -> Set<String> {
        Set(try activity.records().compactMap {
            if case .row(_, let id) = $0.original { id } else { nil }
        })
    }
    /// Everything the activity store keeps about where reading stopped.
    func cursors() throws -> String {
        try activity.reading { db in
            try db.query("SELECT input_id, input_identity, state FROM cursors") {
                [$0.text(0), $0.text(1), $0.text(2)].compactMap { $0 }.joined(separator: " ")
            }.joined(separator: "\n")
        }
    }

    /// Whether the word is anywhere in the activity store's files.
    func activityFilesContain(_ word: String) throws -> Bool {
        try Self.files(under: activity.file.deletingLastPathComponent(), contain: word)
    }
    /// The same for the capture folder, with its snapshots.
    func captureFilesContain(_ word: String) throws -> Bool { try Self.files(under: folder, contain: word) }
    private static func files(under folder: URL, contain word: String) throws -> Bool {
        try FileManager.default.enumerator(at: folder, includingPropertiesForKeys: nil)!.compactMap { $0 as? URL }.contains {
            var isFolder: ObjCBool = false
            guard FileManager.default.fileExists(atPath: $0.path, isDirectory: &isFolder), !isFolder.boolValue else { return false }
            return try Data(contentsOf: $0).range(of: Data(word.utf8)) != nil
        }
    }

    func configure(_ config: MinniConfig) throws {
        try JSONEncoder().encode(config).write(to: folder.appendingPathComponent("config.json"), options: .atomic)
    }
    /// Settings that allow these apps and leave every other undecided.
    func allow(_ bundleIDs: String..., change: (inout MinniConfig) -> Void = { _ in }) throws {
        var config = MinniConfig(excludedApps: [], excludedDomains: [], areasRoot: nil, obsidianVaultRoots: [], appDecisions: [:])
        for id in bundleIDs { config.setDecision(bundleID: id, name: id, .allow, source: .settings, now: 1) }
        change(&config)
        try configure(config)
    }

    /// Captures through the gate, as the agent does, with everything it saw of
    /// the window. The store keeps only the title and the main address.
    @discardableResult
    func capture(
        _ id: String, at ms: Int64 = 1_000, app: AppIdentity = AppIdentity(bundleID: "example.editor", name: "Editor"),
        window: WindowMetadata, kind: String = "ax", text: String = "invented words"
    ) throws -> CaptureInsertResult {
        let gate = CaptureGate(config: try DataDirectory.loadConfig(at: folder))
        let content = try gate.capture(app: app, window: window) { _ in text }
        return try store().insertCapturedEventResult(
            EventInput(id: id, ts: ms, app: app.name, bundleID: app.bundleID, windowTitle: window.title, url: window.url,
                       kind: kind, text: text),
            content: content!)
    }
    @discardableResult
    func capture(
        _ id: String, at ms: Int64 = 1_000, app: String = "Editor", bundle: String = "example.editor",
        title: String = "Draft", address: String? = nil, kind: String = "ax", text: String = "invented words"
    ) throws -> CaptureInsertResult {
        try capture(
            id, at: ms, app: AppIdentity(bundleID: bundle, name: app),
            window: WindowMetadata(title: title, url: address, webAreaURLs: [address].compactMap { $0 }), kind: kind, text: text)
    }

    /// Writes an imported row without the importer, for rows it would not make.
    func importEvent(_ id: String, at ms: Int64 = 1_000, app: String = "Old Browser", bundle: String = "example.old",
                     title: String = "", address: String? = nil, kind: String = "ocr", text: String = "older words",
                     flags: [String] = ["previously-processed-by=example"]) throws {
        _ = try store().insertImportedEvent(EventInput(
            id: id, ts: ms, app: app, bundleID: bundle, windowTitle: title, url: address, kind: kind, text: text,
            source: "pieces-import", flags: flags))
    }
    /// Runs the agent's own importer.
    func runImporter(_ events: [[String: Any]]) throws -> ImportReport {
        let export = root.appendingPathComponent("export-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: export, withIntermediateDirectories: true)
        let lines = try events.map { String(decoding: try JSONSerialization.data(withJSONObject: $0), as: UTF8.self) + "\n" }
        try Data(lines.joined().utf8).write(to: export.appendingPathComponent("workstream_events.jsonl"))
        try Data().write(to: export.appendingPathComponent("workstream_summaries.jsonl"))
        return try PiecesImporter.run(directory: export, store: store(), config: try DataDirectory.loadConfig(at: folder))
    }

    func log(_ lines: String..., to name: String = "perf.log") throws {
        let path = folder.appendingPathComponent(name)
        if !FileManager.default.fileExists(atPath: path.path) { FileManager.default.createFile(atPath: path.path, contents: nil) }
        let handle = try FileHandle(forWritingTo: path)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(lines.map { $0 + "\n" }.joined().utf8))
        try handle.close()
    }
    /// A line as the agent writes it.
    static func line(_ minute: Int, _ reasons: [CaptureExitReason: Int]) -> String {
        String(PerfMinute(
            timestamp: Date(timeIntervalSince1970: Double(minute) * 60 + 7), captures: 0, axDurationsMs: [],
            ocrDurationsMs: [], cpuSeconds: 0, exitReasons: reasons).line.dropLast())
    }

    /// Names of files under `folder` whose bytes, kind or modification time differ
    /// after `work`, and of folders where a file came or went.
    static func changes(in folder: URL, during work: () throws -> Void) throws -> Set<String> {
        func look() throws -> [String: String] {
            var found: [String: String] = [:]
            let files = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: nil)!.compactMap { $0 as? URL }
            for file in [folder] + files {
                var info = stat()
                guard lstat(file.path, &info) == 0 else { throw CocoaError(.fileReadUnknown) }
                let bytes = info.st_mode & S_IFMT == S_IFREG ? try Data(contentsOf: file).base64EncodedString() : ""
                found[file.lastPathComponent] =
                    "\(info.st_mode) \(info.st_ino) \(info.st_mtimespec.tv_sec).\(info.st_mtimespec.tv_nsec) \(bytes)"
            }
            return found
        }
        let before = try look()
        try work()
        let after = try look()
        return Set(before.keys).union(after.keys).filter { before[$0] != after[$0] }
    }
}

/// The capture agent as a second process with the database open, until the test ends.
final class OtherProcess: @unchecked Sendable {
    private let process = childProcess()
    private let input = Pipe()
    private let output = Pipe()

    init(database: URL) throws {
        process.executableURL = URL(fileURLWithPath: "/usr/bin/sqlite3")
        process.arguments = ["-batch", "-bail", database.path]
        process.standardInput = input
        process.standardOutput = output
        try process.run()
    }
    deinit { quit() }
    func quit() {
        try? input.fileHandleForWriting.close()
        process.waitUntilExit()
    }

    /// Returns what the statement printed, once it has been carried out.
    @discardableResult func run(_ sql: String) throws -> String {
        try input.fileHandleForWriting.write(contentsOf: Data("\(sql);\nSELECT 'done';\n".utf8))
        var printed = ""
        while !printed.hasSuffix("done\n") {
            let more = output.fileHandleForReading.availableData
            if more.isEmpty { throw CocoaError(.executableRuntimeMismatch) }
            printed += String(decoding: more, as: UTF8.self)
        }
        return printed.dropLast("done\n".count).trimmingCharacters(in: .whitespacesAndNewlines)
    }
    /// Adds a captured event, bypassing the gate.
    func insert(_ id: String, title: String = "Draft", text: String = "invented words") throws {
        try run("""
            INSERT INTO events VALUES('\(id)',1000,'Editor','example.editor','\(title)',NULL,'ax','\(text)','hash','minni','["keyframe"]',2000)
            """)
    }
}

/// The capture adapter with something else happening at chosen moments.
struct Interrupted: SourceAdapter {
    let base: CaptureSourceAdapter
    var beforeRead: () throws -> Void = {}
    var afterRead: () throws -> Void = {}
    var afterPage: () throws -> Void = {}
    var afterConfirm: () throws -> Void = {}
    var source: SourceID { base.source }
    var reconcilesFirst: Bool { base.reconcilesFirst }
    func inputs() throws -> [SourceInput] { try base.inputs() }
    func read(_ input: SourceInput, after cursor: SourceCursor?) throws -> SourceBatch {
        try beforeRead()
        let batch = try base.read(input, after: cursor)
        try afterRead()
        return batch
    }
    func reconciliation() throws -> Reconciliation {
        let pass = try base.reconciliation()
        return Reconciliation(
            obsolete: { let gone = try pass.obsolete($0); try self.afterPage(); return gone },
            currentInputs: pass.currentInputs, confirm: { try pass.confirm(); try self.afterConfirm() })
    }
}
extension Interrupted: @unchecked Sendable {}

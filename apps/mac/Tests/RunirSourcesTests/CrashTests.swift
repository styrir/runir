import Darwin
import Foundation
import FileLayerSupport
import Testing
import TestSupport
@testable import RunirSources

/// Kills a child process at numbered disk writes and then uses the store it
/// left behind. Takes a spread of points; with RUNIR_CRASH_ALL=1, every one.
@Suite(.limited, .serialized) struct CrashTests {
    /// Something the store does that a crash may interrupt.
    enum Scenario: String, CaseIterable, Codable, Sendable {
        case open, firstIngest, laterIngest, forget, attribution, separateCopies

        static let lines = 3000
        static let marker = "quetzalfeather"

        /// About 300 characters a line: enough for SQLite to copy its log back
        /// into the database several times on the way.
        static func log(_ range: Range<Int>) -> String {
            range.map { line in
                let words = (0..<30).map { "w\((line &* 31 &+ $0 &* 7919) % 20_000)" }.joined(separator: " ")
                return "item-\(line) \(line * 1000) common \(words)\n"
            }.joined()
        }

        /// What was there before, made without interruption.
        func prepare(_ root: URL) throws {
            let log = root.appendingPathComponent("log"), store = root.appendingPathComponent("store")
            switch self {
            case .firstIngest:
                try Data(Self.log(0..<Self.lines).utf8).write(to: log)
                // There already, and open to others, as a folder somebody else made.
                try FileManager.default.createDirectory(at: store, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o755])
            case .laterIngest:
                try Data(Self.log(0..<Self.lines / 2).utf8).write(to: log)
                try ActivityStore(directory: store).ingest(from: adapter(root))
                let handle = try FileHandle(forWritingTo: log)
                try handle.seekToEnd()
                try handle.write(contentsOf: Data(Self.log(Self.lines / 2..<Self.lines).utf8))
                try handle.close()
            case .forget, .attribution:
                try Data(Self.log(0..<200).utf8).write(to: log)
                let store = try ActivityStore(directory: store)
                try store.ingest(from: adapter(root))
                try store.ingest(Self.secrets(in: root))
            case .separateCopies:
                let full = root.appendingPathComponent("source").path
                try git("init", "-q", "-b", "main", full)
                try git("-C", full, "-c", "user.name=Fixture", "-c", "user.email=test@example.invalid",
                        "commit", "-q", "--allow-empty", "-m", "seed")
                let copies = ["copy", "short"].map { root.appendingPathComponent($0).path }
                try git("clone", "-q", full, copies[0])
                try git("clone", "-q", "--depth=1", URL(fileURLWithPath: full).absoluteString, copies[1])
                let activity = try ActivityStore(directory: store)
                try activity.ingest([record("source", at: 4_000_000_000_000, folder: full)] + (0..<1200).map {
                    try record("item-\($0)", at: 4_000_000_000_001 + Int64($0), folder: copies[$0 % 2])
                })
                try ProjectResolver.attribute(in: activity)
                try #require(activity.records().filter { $0.project?.rule == .sameRemote }.count == 1200)
                for copy in copies {
                    try git("-C", copy, "remote", "set-url", "origin", "https://example.invalid/" + leafOf(copy))
                }
            case .open:
                // A Forget whose cleanup a reader held up: opening finishes it.
                try Data().write(to: log)
                let made = root.appendingPathComponent("made")
                let impatient = try ActivityStore(directory: made, migrations: StoreSchema.migrations, busyTimeoutMs: 20)
                try impatient.ingest((0..<200).map { try record("\($0)", text: "common kept \($0)") })
                try impatient.ingest(Self.secrets(in: root))
                let reader = try RawDatabase(impatient.file.path)
                try reader.run("BEGIN; SELECT count(*) FROM records;")
                guard try impatient.forget(.source("secret")).erasure == .waiting else { throw CocoaError(.featureUnsupported) }
                // Copied as it is now, since closing would tidy it up.
                try FileManager.default.copyItem(at: made, to: store)
            }
        }

        /// What is interrupted, and what is done again to finish it.
        func act(_ root: URL) throws {
            let store = try ActivityStore(directory: root.appendingPathComponent("store"))
            switch self {
            case .firstIngest, .laterIngest: try store.ingest(from: adapter(root))
            case .forget: try store.forget(.source("secret"))
            case .open: break
            case .attribution, .separateCopies: _ = try ProjectResolver.attribute(in: store)
            }
        }

        func adapter(_ root: URL) -> LogAdapter { LogAdapter(path: root.appendingPathComponent("log").path) }

        static func secrets(in root: URL) throws -> [ActivityRecord] {
            try (0..<100).map {
                try record("\($0)", source: "secret", folder: root.appendingPathComponent("work-\($0 % 5)").path,
                           text: String(repeating: "\(marker) ", count: 40))
            }
        }
    }

    /// Reads the log under a name that stays the same when a run is copied.
    struct LogAdapter: SourceAdapter {
        let source: SourceID = "lines"
        let path: String
        func inputs() -> [SourceInput] { [SourceInput(id: "log")] }
        func read(_ input: SourceInput, after cursor: SourceCursor?) throws -> SourceBatch {
            try LineAdapter(paths: [], byteLimit: 100_000).read(SourceInput(id: path), after: cursor)
        }
    }

    /// Everything that can be asked of a store, for comparing two.
    struct Content: Equatable {
        let records: [ActivityRecord]
        let found: Set<String>
        let cursor: SourceCursor?
        let projects: [Project]
        init(_ store: ActivityStore) throws {
            records = try store.records()
            found = Set(try store.search("common", limit: 10_000).map(\.id))
            cursor = try store.cursor(of: "lines", inputID: "log")
            projects = try store.projects()
        }
    }

    /// One child's work: a folder of its own and where to die in it.
    struct Job: Codable {
        let scenario: Scenario
        let root: String
        let target: KillingVFS.Target
    }

    /// The child takes the next job by renaming its file, since an exit test
    /// cannot be handed a value.
    static func runNextJob() throws {
        let queue = URL(fileURLWithPath: ProcessInfo.processInfo.environment["RUNIR_CRASH_QUEUE"]!)
        for name in try FileManager.default.contentsOfDirectory(atPath: queue.path).sorted() where name.hasSuffix(".todo") {
            let file = queue.appendingPathComponent(name), taken = file.path + ".taken"
            guard rename(file.path, taken) == 0 else { continue }
            let job = try JSONDecoder().decode(Job.self, from: Data(contentsOf: URL(fileURLWithPath: taken)))
            KillingVFS.install(job.target)
            try job.scenario.act(URL(fileURLWithPath: job.root))
            // Two runs can differ by a change or so at the very end.
            if job.target.change > 0 { kill(getpid(), SIGKILL) }
            try "\(KillingVFS.changes)".write(toFile: job.root + "/changes", atomically: true, encoding: .utf8)
            return
        }
    }

    @Test(arguments: Scenario.allCases, [false, true])
    func aKilledStoreOpensAgainAndCanBeFinished(_ scenario: Scenario, mainFileOnly: Bool) async throws {
        let sandbox = try Sandbox()
        let queue = sandbox.root.appendingPathComponent("queue")
        try FileManager.default.createDirectory(at: queue, withIntermediateDirectories: true)
        setenv("RUNIR_CRASH_QUEUE", queue.path, 1)
        defer { unsetenv("RUNIR_CRASH_QUEUE") }

        // All runs start from copies of one prepared folder.
        let start = sandbox.root.appendingPathComponent("start")
        try FileManager.default.createDirectory(at: start, withIntermediateDirectories: true)
        try scenario.prepare(start)
        func folder(_ change: Int) throws -> URL {
            let root = sandbox.root.appendingPathComponent("run-\(change)")
            try FileManager.default.copyItem(at: start, to: root)
            let job = Job(scenario: scenario, root: root.path, target: .init(change: change, mainFileOnly: mainFileOnly))
            try JSONEncoder().encode(job).write(to: queue.appendingPathComponent("\(change).todo"))
            return root
        }

        // Once without dying, to learn how many changes there are and the right result.
        let whole = try folder(0)
        await #expect(processExitsWith: .success) { try CrashTests.runNextJob() }
        let changes = try #require(Int(String(contentsOf: whole.appendingPathComponent("changes"), encoding: .utf8)))
        try #require(changes > 0)
        let expected = try Content(ActivityStore(directory: whole.appendingPathComponent("store")))
        if scenario == .separateCopies {
            try #require(expected.records.allSatisfy { $0.project?.rule == .git || $0.project?.rule == .shallow })
            try #require(expected.projects.count == 3)
            if !mainFileOnly {
                let cancelled = sandbox.root.appendingPathComponent("cancelled")
                try FileManager.default.copyItem(at: start, to: cancelled)
                let activity = try ActivityStore(directory: cancelled.appendingPathComponent("store"))
                let pass = Task.detached {
                    try ProjectResolver.attribute(in: activity) { _ in withUnsafeCurrentTask { $0?.cancel() } }
                }
                await #expect(throws: CancellationError.self) { try await pass.value }
                try check(scenario, cancelled, expected, "cancelled after discovery")
            }
        }

        let wantsAll = ProcessInfo.processInfo.environment["RUNIR_CRASH_ALL"] == "1"
        let points = wantsAll || changes <= 6 ? Array(1...changes) : (0..<6).map { 1 + $0 * (changes - 1) / 5 }
        for batch in stride(from: 0, to: points.count, by: 8).map({ points[$0..<min($0 + 8, points.count)] }) {
            let roots = try batch.map { ($0, try folder($0)) }
            await withTaskGroup(of: Void.self) { group in
                for _ in roots { group.addTask { await #expect(processExitsWith: .signal(SIGKILL)) { try CrashTests.runNextJob() } } }
            }
            await withTaskGroup(of: Void.self) { group in
                for (change, root) in roots {
                    group.addTask {
                        let place: Comment = "\(scenario.rawValue), killed at change \(change) of \(changes)"
                        #expect(throws: Never.self, place) { try check(scenario, root, expected, place) }
                        try? FileManager.default.removeItem(at: root)
                    }
                }
            }
        }
        print("CRASH \(scenario.rawValue)\(mainFileOnly ? " (database file only)" : ""): \(points.count) of \(changes) points")
    }

    /// The parent has never had this store open, so this is a fresh start.
    func check(_ scenario: Scenario, _ root: URL, _ expected: Content, _ place: Comment) throws {
        let folder = root.appendingPathComponent("store")
        if try !FileManager.default.contentsOfDirectory(atPath: folder.path).isEmpty {
            #expect(try FileManager.default.attributesOfItem(atPath: folder.path)[.posixPermissions] as? Int == 0o700, place)
        }
        do {
            let store = try ActivityStore(directory: folder)
            #expect(try store.locked { try store.database.query("PRAGMA integrity_check") { $0.text(0) } } == ["ok"], place)
            #expect(throws: Never.self, place) {
                try store.locked { try store.database.execute("INSERT INTO records_fts(records_fts, rank) VALUES('integrity-check', 1)") }
            }
            // Records, index and cursor tell the same story: all that lies
            // before the cursor and nothing after it.
            let content = try Content(store)
            if scenario == .separateCopies {
                let joined = content.records.filter { $0.project?.rule == .sameRemote }.count
                #expect(joined == 0 || joined == 1200, place)
            }
            let lines = content.records.filter { $0.source == "lines" }
            let log = (try? Data(contentsOf: root.appendingPathComponent("log"))) ?? Data()
            let read = log.prefix(Int(content.cursor?.position ?? 0)).split(separator: 0x0A).count
            #expect(lines.count == read, place)
            #expect(content.found == Set(content.records.filter { $0.text.contains("common") }.map(\.id)), place)
        }
        try scenario.act(root)
        let store = try ActivityStore(directory: folder)
        let finished = try Content(store)
        if scenario == .separateCopies {
            #expect(finished.records.map(\.project) == expected.records.map(\.project), place)
            #expect(try ProjectResolver.attribute(in: store).isEmpty, place)
        }
        #expect(Self.comparable(finished, root) == Self.comparable(expected, root.deletingLastPathComponent().appendingPathComponent("run-0")), place)
        if scenario == .forget || scenario == .open {
            #expect(try store.pendingErasure() == nil, place)
            for file in try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil) {
                let text = String(decoding: try Data(contentsOf: file), as: Unicode.ASCII.self).lowercased()
                #expect(!text.contains(Scenario.marker.dropFirst(2)), place)
            }
        }
        if scenario == .forget || scenario == .open { #expect(try store.ingest(Scenario.secrets(in: root)).forgotten == 100, place) }
    }

    /// Leaves out where the test happened to put a run.
    static func comparable(_ content: Content, _ root: URL) -> [String] {
        func local(_ path: String?) -> String { (path ?? "-").replacingOccurrences(of: root.path, with: "") }
        return content.records.map {
            var original = "-"
            if case .file(let path, let offset) = $0.original { original = "\(local(path)):\(offset)" }
            return "\($0.id) \($0.startMs) \(local($0.workingFolder)) \(original) \($0.project?.projectID ?? "-") \($0.project?.confidence ?? -1) \($0.text)"
        } + content.found.sorted() + ["\(String(describing: content.cursor))"] + content.projects.map { "\($0.id) \($0.name) \(local($0.rootFolder))" }
    }
}

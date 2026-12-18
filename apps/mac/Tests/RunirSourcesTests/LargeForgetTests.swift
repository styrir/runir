import Darwin
import Foundation
import FileLayerSupport
import Testing
import TestSupport
@testable import RunirSources

/// Forget on a store so large that SQLite needs temporary files to rewrite it: about 130 MB, where the rewrite
/// once failed from 85 MB on. What is searched is the bytes of the files, not what the store says about itself.
@Suite(.limited, .serialized) struct LargeForgetTests {
    let sandbox: Sandbox
    init() throws { sandbox = try Sandbox() }

    /// The words, the project's name and its folder. None is part of anything that stays.
    static let secrets = ["quetzalfeather", "wagtailstone", "kittiwakebrook"]
    static let kept = 40_000, dropped = 2_000

    /// Written with SQL of its own: making this many records one by one would take most of the time.
    /// The records to forget lie between the others, on pages they share. Every fifth of them is long enough to fill
    /// pages of its own, which SQLite frees without wiping them.
    static func fill(_ store: ActivityStore) throws {
        try store.save(Project(id: "keep", name: "Orchard", rootFolder: "/work/orchard"))
        try store.save(Project(id: "drop", name: "Wagtailstone", rootFolder: "/work/kittiwakebrook"), automatic: true)
        // Few long words rather than many short ones: indexing them is what takes the time.
        let filler = (0..<80).map { "inventedpaddingword\($0 * 7919 % 1000)" }.joined(separator: " ")
        _ = try store.locked { try store.database.run("""
            WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < \(kept + dropped))
            INSERT INTO records(id, source, source_reference, kind, start_ms, end_ms, working_folder, project_id, project_confidence, text)
            SELECT lower(hex(randomblob(32))), iif(i % 21 = 0, 'drop', 'keep'), 'item-' || i, 'agent-turn', i * 1000, i * 1000,
                   iif(i % 21 = 0, '/work/kittiwakebrook/part-' || (i % 5), '/work/orchard'), iif(i % 21 = 0, 'drop', 'keep'), 1,
                   iif(i % 21 = 0, 'common quetzalfeather' || i || ' ', 'common kept' || i || ' ') || ?1
                       || iif(i % 105 = 0, replace(hex(zeroblob(1400)), '00', ' quetzalfeather'), '')
            FROM n
            """, [.text(filler)]) }
    }

    /// Which of the secrets are in any file of the store, or in a temporary file SQLite left.
    static func left(in folder: URL) throws -> [String] {
        let manager = FileManager.default
        var files = try manager.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
        files += try manager.contentsOfDirectory(at: manager.temporaryDirectory, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.hasPrefix("etilqs_") }
        var found: Set<String> = []
        for file in files {
            // Another program's temporary file may be gone by now.
            guard let bytes = try? Data(contentsOf: file, options: .alwaysMapped) else { continue }
            for secret in secrets {
                // Both spellings the store has: as written, and folded by the text index.
                for word in [secret, secret.capitalized] where contains(bytes, word) { found.insert(secret) }
            }
        }
        return found.sorted()
    }

    private static func contains(_ bytes: Data, _ word: String) -> Bool {
        bytes.withUnsafeBytes { bytes in
            guard let start = bytes.baseAddress else { return false }
            return memmem(start, bytes.count, word, word.utf8.count) != nil
        }
    }

    static func size(_ store: ActivityStore) throws -> Int {
        try FileManager.default.attributesOfItem(atPath: store.file.path)[.size] as? Int ?? 0
    }

    @Test func forgettingInALargeStoreLeavesNothingInAnyFile() throws {
        let store = try sandbox.store()
        try Self.fill(store)
        #expect(store.mergeLog(patience: 60))
        #expect(try Self.size(store) > 100_000_000)
        #expect(try Self.left(in: sandbox.storeFolder) == Self.secrets.sorted())

        #expect(try store.forget(.project("drop")) == ForgetResult(removed: Self.dropped, erasure: .complete))

        #expect(try Self.left(in: sandbox.storeFolder) == [])
        #expect(try store.count() == Self.kept)
    }

    /// Whether the words are still there. The name and the folder are on small pages, which SQLite may have used again.
    static func wordsAreLeft(in folder: URL) throws -> Bool { try left(in: folder).contains(secrets[0]) }

    /// Earlier builds ran on the library of macOS, which leaves the text of deleted rows in free pages. The bundled
    /// one wipes it, and then these tests would not show that the rewrite clears the file by itself.
    static func deleteAsEarlierBuilds(_ store: ActivityStore) throws {
        try store.locked { try store.database.execute("PRAGMA secure_delete=FAST") }
    }

    /// What an earlier version left when it could not rewrite the file: the records gone, the note that an erasure
    /// is due, and the old pages as they were.
    static func forgetWithoutRewriting(_ store: ActivityStore) throws {
        try store.locked {
            try Self.deleteAsEarlierBuilds(store)
            try store.database.transaction {
                try store.database.execute("""
                    INSERT INTO forgotten(id) SELECT id FROM records WHERE project_id='drop';
                    DELETE FROM records WHERE project_id='drop';
                    DELETE FROM projects WHERE id='drop';
                    INSERT INTO records_fts(records_fts) VALUES('rebuild');
                    INSERT INTO erasures DEFAULT VALUES;
                    """)
            }
        }
        try #require(store.mergeLog(patience: 60))
    }

    @Test func aStoreWithTextLeftByAnEarlierForgetIsCleanedByTheNextForgetOrLaunch() throws {
        let copy = sandbox.root.appendingPathComponent("copy")
        do {
            let store = try sandbox.store()
            try Self.fill(store)
            try Self.forgetWithoutRewriting(store)
            try #require(try Self.wordsAreLeft(in: sandbox.storeFolder))
            try FileManager.default.copyItem(at: sandbox.storeFolder, to: copy)

            // Forgetting something else is enough.
            #expect(try store.forget(.timeMs(1000..<1001)) == ForgetResult(removed: 1, erasure: .complete))
            #expect(try Self.left(in: sandbox.storeFolder) == [])
        }
        try #require(try Self.wordsAreLeft(in: copy))
        let store = try ActivityStore(directory: copy)
        #expect(try Self.left(in: copy) == [])
        #expect(try store.count() == Self.kept)
    }

    /// One writer uses the same store, the other one of its own, as a second process would.
    @Test(arguments: [true, false]) func anIngestDuringTheCleanLosesNothing(_ isSameStore: Bool) throws {
        let store = try sandbox.store()
        try Self.fill(store)
        let other = isSameStore ? store : try ActivityStore(directory: sandbox.storeFolder)
        let progress = Progress(), done = DispatchSemaphore(value: 0)
        Thread.detachNewThread {
            while !progress.isFinished {
                do {
                    let isGone = try other.count(matching: ActivityFilter(sources: ["drop"])) == 0
                    let report = try other.ingest([record("new-\(progress.saved)", source: "new", text: "common dotterelmarsh")])
                    #expect(report.inserted == 1)
                    progress.save(afterDeletion: isGone)
                } catch { Issue.record(error) }
            }
            done.signal()
        }
        let result = try store.forget(.project("drop"))
        let during = progress.duringTheClean
        progress.finish()
        done.wait()

        #expect(result.removed == Self.dropped)
        // It gets in between the steps, instead of after the last one. The other store clears the file itself first.
        if isSameStore { #expect(during > 0 && result.erasure == .complete) }
        // Then they can have been in each other's way.
        if result.erasure != .complete { #expect(try store.finishErasing()) }
        #expect(try Self.left(in: sandbox.storeFolder) == [])
        #expect(try store.search("dotterelmarsh", limit: 100_000).count == progress.saved)
        #expect(try store.count() == Self.kept + progress.saved)
        try Self.checkIndex(store)
    }

    final class Progress: @unchecked Sendable {
        private let lock = NSLock()
        private var finished = false, count = 0, during = 0
        var isFinished: Bool { lock.withLock { finished } }
        var saved: Int { lock.withLock { count } }
        var duringTheClean: Int { lock.withLock { during } }
        func finish() { lock.withLock { finished = true } }
        func save(afterDeletion: Bool) { lock.withLock { count += 1; if afterDeletion { during += 1 } } }
    }

    static func checkIndex(_ store: ActivityStore) throws {
        let answer = try store.locked {
            // Throws if the index and the records disagree.
            try store.database.execute("INSERT INTO records_fts(records_fts, rank) VALUES('integrity-check', 1)")
            return try store.database.query("PRAGMA integrity_check") { $0.text(0) }
        }
        #expect(answer == ["ok"])
    }

    // MARK: In a process of its own

    /// What the child does: forget, and die before its n-th change to a file, or have no file grow beyond a limit.
    struct Job: Codable {
        let folder: String
        var change = 0
        var fileLimit: UInt64?
    }

    static func runJob() throws {
        let job = try JSONDecoder().decode(Job.self, from: Data(ProcessInfo.processInfo.environment["RUNIR_LARGE_FORGET"]!.utf8))
        KillingVFS.install(.init(change: job.change, mainFileOnly: false))
        let folder = URL(fileURLWithPath: job.folder)
        let store = try ActivityStore(directory: folder)
        try deleteAsEarlierBuilds(store)
        if let limit = job.fileLimit {
            signal(SIGXFSZ, SIG_IGN)
            var size = rlimit(rlim_cur: limit, rlim_max: limit)
            guard setrlimit(RLIMIT_FSIZE, &size) == 0 else { throw CocoaError(.featureUnsupported) }
        }
        let result = try store.forget(.project("drop"))
        let found = try store.count(matching: ActivityFilter(sources: ["drop"])) + store.search("quetzalfeather21").count
            + store.recollect("quetzalfeather21").matches.count + store.projects().count { $0.id == "drop" }
        try "\(KillingVFS.changes) \(result.removed) \(found) \(result.erasure.explanation ?? "complete")"
            .write(to: folder.deletingLastPathComponent().appendingPathComponent("result"), atomically: true, encoding: .utf8)
        // Ends like a process that is stopped, without closing the store.
        _exit(0)
    }

    /// Runs the child on a copy of the store and gives what it wrote.
    func run(_ job: Job, expecting condition: ExitTest.Condition) async throws -> [String] {
        let result = sandbox.root.appendingPathComponent("result")
        try? FileManager.default.removeItem(at: result)
        setenv("RUNIR_LARGE_FORGET", String(decoding: try JSONEncoder().encode(job), as: UTF8.self), 1)
        defer { unsetenv("RUNIR_LARGE_FORGET") }
        await #expect(processExitsWith: condition) { try LargeForgetTests.runJob() }
        return (try? String(contentsOf: result, encoding: .utf8))?.split(separator: " ", maxSplits: 3).map(String.init) ?? []
    }

    func copy() throws -> URL {
        let folder = sandbox.root.appendingPathComponent("copy")
        try? FileManager.default.removeItem(at: folder)
        try FileManager.default.copyItem(at: sandbox.storeFolder, to: folder)
        return folder
    }

    /// Where to die, as a part of all changes to files that a Forget makes.
    @Test(arguments: [0.3, 0.6, 0.9]) func aForgetKilledAnywhereIsFinishedByTheNextLaunch(_ part: Double) async throws {
        do { try Self.fill(try sandbox.store()) }
        let whole = try await run(Job(folder: copy().path), expecting: .success)
        try #require(whole.count == 4 && whole[3] == "complete")
        let changes = try #require(Int(whole[0]))

        let folder = try copy()
        _ = try await run(Job(folder: folder.path, change: Int(Double(changes) * part)), expecting: .signal(SIGKILL))
        #expect(try Self.wordsAreLeft(in: folder))
        let store = try ActivityStore(directory: folder)
        // Without this the kill came before the deletion, and the launch had nothing to finish.
        #expect(try store.count(matching: ActivityFilter(sources: ["drop"])) == 0)
        #expect(try Self.left(in: folder) == [])
        #expect(try store.count() == Self.kept)
        #expect(try store.pendingErasure() == nil)
        try Self.checkIndex(store)
    }

    @Test func aCleanThatCannotFinishSaysSoHidesTheRecordsAndEndsAtTheNextLaunch() async throws {
        do { try Self.fill(try sandbox.store()) }
        let folder = try copy()
        // As on a full disk: the file cannot be written a second time.
        let result = try await run(Job(folder: folder.path, fileLimit: 80_000_000), expecting: .success)
        try #require(result.count == 4)
        #expect(result[1] == "\(Self.dropped)")
        #expect(result[2] == "0", "a forgotten record can still be read")
        #expect(result[3].hasPrefix("Forgotten activity is hidden, but its text is still on this disk."))
        #expect(try Self.wordsAreLeft(in: folder))

        let store = try ActivityStore(directory: folder)
        #expect(try Self.left(in: folder) == [])
        #expect(try store.count() == Self.kept)
    }
}
